// ============================================================================
// Kylix VM - File 1 of 2: BEAM Engine (Terms, Loader, Scheduler, Interpreter)
// Pure Rust std, zero external crates, Erlang/OTP 29 .beam compatible.
// ============================================================================

#![cfg_attr(stencils, feature(rust_preserve_none_cc))]

mod kylix_bif;
use kylix_bif::{aside, crypto_nif, dist, file_nif, inet_drv, packet_parser, port_program, socket_nif, tty_nif, zlib_nif, zstd_nif};

use std::cell::RefCell;
use std::cmp::{Ordering, Reverse};
use std::collections::{BTreeMap, BTreeSet, BinaryHeap, HashMap, VecDeque};
use std::env;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};

// ============================================================================
// Memory: a number of pools, fixed at the start
// ============================================================================

/// All the memory of the thread of the VM comes from `pools`. What other threads need is of malloc.
mod memory {
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::{Cell, UnsafeCell};
    use std::ptr::null_mut;
    use std::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};
    use std::time::{Duration, Instant};
    use pools::Pools;

    struct Global<A>(UnsafeCell<A>);
    // SAFETY: only the thread of the VM uses it; see `VM`.
    unsafe impl<A> Sync for Global<A> {}

    /// Only addresses: the system gives memory to the parts that are used.
    const REGION: usize = 256 << 30;
    /// Where the region starts. No address is in it before `init`.
    static BASE: AtomicUsize = AtomicUsize::new(1 << 63);
    /// Blocks of the region that other threads freed, linked by their first word.
    static REMOTE: AtomicPtr<u8> = AtomicPtr::new(null_mut());

    thread_local! {
        /// Whether this thread is the one of the VM.
        static VM: Cell<bool> = const { Cell::new(false) };
        static LAST: Cell<Option<Instant>> = const { Cell::new(None) };
    }

    extern "C" {
        fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
        fn getenv(name: *const std::ffi::c_char) -> *const std::ffi::c_char;
    }

    /// Makes this thread the one of the VM. How much memory it may have is in -target, in the
    /// arguments, or KYLIX_TARGET. If they are not there, -pools or KYLIX_POOLS is how many pools of
    /// 2 MB to take at the start. The arguments of a program made by `kylix build` are its own: it
    /// gives the target that it was built with.
    pub fn init(built: Option<u64>) {
        let given = |option: &str, name: &str| {
            let v = std::env::args_os().filter(|_| built.is_none()).take_while(|a| a != "-extra" && a != "--").skip_while(|a| a != option).nth(1);
            v.or_else(|| std::env::var_os(name)).map(|v| v.to_string_lossy().into_owned())
        };
        let bad = |what: &str, v: &str| -> ! { eprintln!("{what}: {v:?}"); std::process::exit(1) };
        let size = match (given("-target", "KYLIX_TARGET"), given("-pools", "KYLIX_POOLS")) {
            (Some(v), _) => pools::Size::Target(bytes(&v).unwrap_or_else(|| bad("The memory of the VM is a size as 512KB, 8MB or 1GB", &v))),
            (None, Some(v)) => pools::Size::Pools(v.parse().ok().filter(|n| pools::RANGE.contains(n)).unwrap_or_else(|| bad("The number of memory pools is 4 or more, 2 MB each", &v))),
            (None, None) => {
                // These compile whole applications: with 8 MB they do, in up to six times the time.
                // rebar3 is a script: its name is after the options of escript.
                let mut names = std::env::args_os().filter(|a| !a.as_encoded_bytes().starts_with(b"-")).map(|a| std::path::Path::new(&a).file_name().unwrap_or_default().to_os_string());
                let mut next = || names.next().and_then(|n| n.into_string().ok()).unwrap_or_default();
                let tool = built.is_none() && match next().as_str() {
                    "escript" => matches!(next().as_str(), "rebar3" | "rebar"),
                    n => matches!(n, "kylix" | "erlc" | "dialyzer" | "typer"),
                };
                pools::Size::Target(built.filter(|t| *t > 0).map_or(if tool { pools::TOOL } else { pools::DEFAULT }, |t| t as _))
            }
        };
        // SAFETY: a new private mapping: readable, writable, anonymous and without reserve.
        unsafe {
            let at = mmap(null_mut(), REGION + pools::PAGE, 3, 0x4022, -1, 0);
            if at as isize == -1 { eprintln!("no addresses for the memory pools"); std::process::exit(1); }
            let base = (at as usize).next_multiple_of(pools::PAGE);
            (*Pools::the()).start(base, size);
            BASE.store(base, Ordering::Relaxed);
        }
        VM.set(true);
    }

    /// A size with its unit, that is MB if there is none.
    fn bytes(text: &str) -> Option<usize> {
        let text = text.trim().to_ascii_uppercase();
        let digits = text.trim_end_matches(|c: char| !c.is_ascii_digit());
        let shift = match text[digits.len()..].trim() { "K" | "KB" => 10, "" | "M" | "MB" => 20, "G" | "GB" => 30, _ => return None };
        digits.parse::<usize>().ok().filter(|n| *n > 0 && *n <= REGION >> shift).map(|n| n << shift)
    }

    #[inline(always)]
    fn round(size: usize) -> usize { (size + 15) & !15 }
    #[inline(always)]
    fn ours(block: *mut u8) -> bool { (block as usize).wrapping_sub(BASE.load(Ordering::Relaxed)) < REGION }

    /// Does the work of each second. Whether it was time for it.
    pub fn tick(now: Instant) -> bool {
        if LAST.get().is_some_and(|t| now - t < Duration::from_secs(1)) { return false; }
        LAST.set(Some(now));
        // SAFETY: the blocks in the list are free and have the size of a pointer at least.
        unsafe {
            let mut block = REMOTE.swap(null_mut(), Ordering::Acquire);
            while !block.is_null() {
                let next = *(block as *mut *mut u8);
                (*Pools::the()).free(block);
                block = next;
            }
            (*Pools::the()).tick();
        }
        true
    }

    /// See `Pools::sparse`. For what can move a block that it owns.
    pub fn sparse(block: *mut u8) -> bool { ours(block) && unsafe { (*Pools::the()).sparse(block) } }

    /// The memory the process may have. 0 if it has a number of pools.
    pub fn limit() -> usize { pools::limit() }
    /// For the machine code: where to look for the page that has blocks of a size.
    #[allow(dead_code)]
    pub fn block_page(size: usize) -> usize { pools::current(round(size)) }

    /// Whether the page of an address is in memory. What only tidies up leaves the others alone.
    pub fn present<T>(at: *const T) -> bool { pools::present(at as usize) }

    /// What another thread will use is made here: it never touches the memory of the VM, whose pages come and go.
    /// Between bringing a page and a call to the system, the other thread could take it away.
    pub fn outside<R>(f: impl FnOnce() -> R) -> R {
        let vm = VM.replace(false);
        let r = f();
        VM.set(vm);
        r
    }

    pub struct Memory;

    // SAFETY: a block goes back to where its address says it came from.
    unsafe impl GlobalAlloc for Memory {
        #[inline]
        unsafe fn alloc(&self, l: Layout) -> *mut u8 {
            if VM.get() && l.align() <= 16 {
                let block = (*Pools::the()).alloc(round(l.size()));
                if !block.is_null() { return block; }
            }
            System.alloc(l)
        }

        #[inline]
        unsafe fn dealloc(&self, block: *mut u8, l: Layout) {
            if !ours(block) { return System.dealloc(block, l); }
            if VM.get() { return (*Pools::the()).free(block); }
            let mut first = REMOTE.load(Ordering::Relaxed);
            loop {
                *(block as *mut *mut u8) = first;
                match REMOTE.compare_exchange_weak(first, block, Ordering::Release, Ordering::Relaxed) {
                    Ok(_) => return,
                    Err(now) => first = now,
                }
            }
        }

        unsafe fn realloc(&self, block: *mut u8, l: Layout, size: usize) -> *mut u8 {
            if !ours(block) { return System.realloc(block, l, size); }
            if round(l.size()) == round(size) || VM.get() && (*Pools::the()).fits(block, round(size)) { return block; }
            let to = self.alloc(Layout::from_size_align_unchecked(size, l.align()));
            if !to.is_null() {
                std::ptr::copy_nonoverlapping(block, to, l.size().min(size));
                self.dealloc(block, l);
            }
            to
        }
    }

    // ---- pools: the memory has a limit, and the system is never asked for more. If the number of pools
    // is given, all of it is taken at the start. With a target there are few pages at first, and more
    // when processes wait too much for them; see `Pager::grow`.
    // A pool has 512 pages of 4 KB. Most are active, with the blocks; 30% are for compressed pages. An
    // address keeps its block, but the page of memory behind it changes: this module is a pager, as
    // those of operating systems. Nothing of this has a cost while there are free pages. When there are
    // none, the pages with the least use are compressed, and when there is no place for them the oldest
    // compressed ones go to a file.

    mod pools {
        use super::{getenv, mmap, Global, REGION};
        use std::cell::UnsafeCell;
        use std::ffi::{c_char, c_int, c_void, CStr};
        use std::ptr::{copy_nonoverlapping, null, null_mut};
        use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU8, AtomicUsize, Ordering::{Acquire, Relaxed, Release}};
        use std::time::Instant;

        /// When memory is short, a small page has less in it that nobody needs: with 8 MB, a login in the
        /// ems-bus of the tests takes a tenth of the time that it takes with 16 KB. But each one may be a
        /// part of memory for the system, that has a limit of them; see `parts`.
        pub const PAGE: usize = 4 << 10;
        /// Pages in a pool.
        const POOL: usize = (2 << 20) / PAGE;
        /// Pages that are watched together.
        const GROUP: usize = 16;
        /// How many pools there can be, if somebody says it.
        pub const RANGE: std::ops::RangeInclusive<usize> = 4..=REGION / PAGE / POOL;
        /// The memory that the VM may have.
        pub enum Size { Target(usize), Pools(usize) }
        pub const DEFAULT: usize = 8 << 20;
        pub const TOOL: usize = 128 << 20;
        /// Of a target, what the libraries and the tables of the pager need at the start, and of a small one
        /// no more than 40%. After that it is measured each second.
        const OTHERS: usize = 900 << 10;
        /// The VM needs so many pages to work, and with a target it starts with so many at most.
        const LEAST: usize = (512 << 10) / PAGE;
        const FIRST: usize = (4 << 20) / PAGE;
        /// The objective: 99.9% of the turns of the processes wait for memory less than 100 us. So there
        /// is a budget of one turn in 1000, and each 100 us that a turn waits takes one from it. When
        /// the budget is spent there are more pages, up to the target.
        const TURNS: u32 = 1000;
        const WAIT: u64 = 100_000;
        /// Compressed pages are chains of these in memory.
        const BLOCK: usize = 256;
        /// They go to the file many together, in parts of this size. A place there is a number of units.
        const PART: usize = 32 << 10;
        const UNIT: usize = 16;
        /// Pages compressed at a time.
        const BATCH: usize = 32;
        /// The places for pages in the region: those with blocks, the stack of the VM and the table of lists.
        const HEAP: usize = (160 << 30) / PAGE;
        const STACK: usize = (16 << 30) / PAGE;
        const PLACES: usize = REGION / PAGE;
        pub const TABLE: usize = REGION - (HEAP + STACK) * PAGE - HEAP * std::mem::size_of::<Info>();
        /// The part of the stack that is never taken away: its start, and what is around its end. The
        /// system uses it in calls that nobody prepares.
        const FIXED: usize = 64 << 10;
        /// The most of the stack that the pager uses.
        const NEEDS: usize = 64 << 10;
        /// After so many seconds without use, a page is not kept compressed: it goes to the file.
        const LONG: u32 = 30;
        const NOBODY: u32 = u32::MAX;

        extern "C" {
            fn memfd_create(name: *const c_char, flags: u32) -> c_int;
            fn fallocate(fd: c_int, mode: c_int, offset: i64, len: i64) -> c_int;
            fn ftruncate(fd: c_int, len: i64) -> c_int;
            fn mprotect(addr: *mut u8, len: usize, prot: c_int) -> c_int;
            fn open(path: *const c_char, flags: c_int, ...) -> c_int;
            fn pwrite(fd: c_int, from: *const u8, n: usize, offset: i64) -> isize;
            fn pread(fd: c_int, to: *mut u8, n: usize, offset: i64) -> isize;
            fn syscall(number: i64, ...) -> i64;
            fn sigaction(signal: c_int, new: *const Action, old: *mut Action) -> c_int;
            fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
            fn __errno_location() -> *mut c_int;
        }

        fn die(why: &str) -> ! {
            eprintln!("Kylix, memory pools: {why}: {}", std::io::Error::last_os_error());
            std::process::abort();
        }

        /// The memory that can be taken now: of the machine, and of the container if it has a limit.
        fn available() -> Option<usize> {
            let read = |name: &str| std::fs::read_to_string(name).ok();
            let number = |name: &str| read(name)?.trim().parse::<usize>().ok();
            let machine = read("/proc/meminfo")?.lines().find_map(|l| l.strip_prefix("MemAvailable:")?.trim().strip_suffix(" kB")?.parse::<usize>().ok())? << 10;
            let group = |limit: &str, used: &str| Some(number(limit)?.saturating_sub(number(used)?));
            let container = group("/sys/fs/cgroup/memory.max", "/sys/fs/cgroup/memory.current")
                .or_else(|| group("/sys/fs/cgroup/memory/memory.limit_in_bytes", "/sys/fs/cgroup/memory/memory.usage_in_bytes"));
            Some(machine.min(container.unwrap_or(usize::MAX)))
        }

        // ---- the pager

        /// Where the page of a place is, in the highest bits, with its size if it is compressed and a
        /// number: of the page of memory, of the first block, or of the first block in the file.
        const NONE: u64 = 0;
        const ACTIVE: u64 = 1 << 60;
        /// Free, but still there: the next one to use the place finds it ready.
        const KEPT: u64 = 2 << 60;
        const PACKED: u64 = 3 << 60;
        const DISK: u64 = 4 << 60;
        fn kind(e: u64) -> u64 { e & 15 << 60 }
        fn size(e: u64) -> usize { (e >> 32) as usize & 0xff_ffff }
        /// Whether it is compressed by words.
        const WORDS: u64 = 1 << 56;

        /// A page of memory of an active pool.
        #[derive(Clone, Copy)]
        struct Frame {
            place: u32, next: u32, prev: u32, used: bool, armed: bool,
            /// Where the same content is in the file, as in an entry. The page is then protected, to
            /// know when it changes. Or NONE.
            copy: u64,
        }

        /// To know what is in use, the pages of some pools are protected ("armed") while memory is
        /// short: the first use of each one is a fault, that is counted.
        #[derive(Clone, Copy)]
        struct Pool { armed: u32, touches: u32, since: u32, second: u32 }

        #[repr(C)]
        #[derive(Clone, Copy)]
        struct Part { base: *const u8, len: usize }

        struct Pager {
            base: usize,
            fd: c_int,
            places: *mut u64,
            frames: *mut Frame,
            pools: *mut Pool,
            /// How many active pages there are, the first free one and how many are.
            active: usize,
            free: u32,
            free_len: usize,
            /// How many active pages and blocks there may be.
            most: usize,
            most_blocks: usize,
            /// The turn that was the last to wait, for how long, and what is spent of the budget that
            /// started at a turn. And how many times there were more pages.
            turn: u32,
            waited: u64,
            spent: u32,
            since: u32,
            grown: u32,
            /// The active pages before this one already have all their memory.
            ready: u32,
            /// The most memory for the process, the part that is not in pages, and the pages given back for
            /// it to grow.
            target: usize,
            others: usize,
            lost: usize,
            /// The first of these. They are in a list, for when there is room again.
            gone: u32,
            /// Pages being watched.
            armed: usize,
            hand: usize,
            /// Counts the pages that were needed.
            time: u32,
            seconds: u32,
            /// The end of the stack of the VM now, and the lowest place that it had.
            sp: usize,
            deepest: u32,
            /// The compressed pages. Each block has the next one of its page, and the first one its place.
            store: *mut u8,
            blocks: usize,
            next: *mut u32,
            owner: *mut u32,
            /// Of the first block: where the same content is in the file, or NOBODY.
            copy: *mut u32,
            /// Of the first block: the second when the page was last known to be in use.
            used: *mut u32,
            spare: u32,
            spare_len: usize,
            swap_hand: usize,
            /// Room to compress to and read to, the table of the compressor, and where a page is
            /// filled before it is in its place.
            scratch: *mut u8,
            table: *mut u32,
            window: *mut u8,
            disk: Disk,
            seen: Seen,
            last_total: u64,
            last_pauses: u64,
            thrash_streak: u8,
            thrash_warned: bool,
        }

        #[derive(Clone, Copy)]
        struct Seen { touched: u64, packed: u64, bytes: u64, unpacked: u64, written: u64, direct: u64, read: u64, moved: u64, pauses: u64, longest: u64, total: u64 }

        static PAGER: Global<Pager> = Global(UnsafeCell::new(Pager {
            base: 0, fd: -1, places: null_mut(), frames: null_mut(), pools: null_mut(), active: 0, free: NOBODY, free_len: 0, most: 0, most_blocks: 0, turn: 0, waited: 0, spent: 0, since: 0, grown: 0, ready: 0, target: 0, others: OTHERS, lost: 0, gone: NOBODY, armed: 0,
            hand: 0, time: 0, seconds: 0, sp: 0, deepest: NOBODY, store: null_mut(), blocks: 0, next: null_mut(), owner: null_mut(), copy: null_mut(), used: null_mut(), spare: NOBODY, spare_len: 0,
            swap_hand: 0, scratch: null_mut(), table: null_mut(), window: null_mut(),
            disk: Disk { fd: -1, ring: -1, sq: null_mut(), cq: null_mut(), entries: null_mut(), off: [0; 18], buffers: null_mut(), has: [NOBODY; BUFFERS], going: [false; BUFFERS], missed: [NOBODY; QUEUE], last: [0; BUFFERS], time: 0, filling: 0, filled: PART, live: null_mut(), needed: 0, hand: 0, after: null_mut(), free: NOBODY, free_len: 0, end: 0 },
            seen: Seen { touched: 0, packed: 0, bytes: 0, unpacked: 0, written: 0, direct: 0, read: 0, moved: 0, pauses: 0, longest: 0, total: 0 },
            last_total: 0, last_pauses: 0, thrash_streak: 0, thrash_warned: false,
        }));
        /// The pager never touches the memory that it manages, so who has the lock does not fault.
        static LOCK: AtomicBool = AtomicBool::new(false);
        /// How many times a page had to be brought.
        static FAULTS: AtomicU32 = AtomicU32::new(0);
        /// Counts the turns of the processes.
        static TURN: AtomicU32 = AtomicU32::new(0);
        /// A process gets its turn.
        #[inline(always)]
        pub fn turn() { TURN.store(TURN.load(Relaxed).wrapping_add(1), Relaxed); }
        /// The most that a call to the system moves at a time: more could be more than there is.
        static MOST: AtomicUsize = AtomicUsize::new(1 << 20);
        fn some(n: usize) -> usize { n.min(MOST.load(Relaxed)) }
        /// Where the region starts, once there are pools.
        static REGION_AT: AtomicUsize = AtomicUsize::new(1 << 63);

        fn on_stack(at: usize) -> bool { at.wrapping_sub(REGION_AT.load(Relaxed)).wrapping_sub(HEAP * PAGE) < STACK * PAGE }

        /// Use a byte as if it changed: after that, reading and writing its page are not faults.
        unsafe fn touch(at: *mut u8) {
            // The compiler must not know that it is zero, or it takes this away.
            AtomicU8::from_ptr(at).fetch_or(std::hint::black_box(0), Relaxed);
        }

        pub fn limit() -> usize { unsafe { locked(|p| p.target) } }

        static LOCK_OWNER: AtomicUsize = AtomicUsize::new(0);

        unsafe fn locked<R>(f: impl FnOnce(&mut Pager) -> R) -> R {
            extern "C" {
                fn pthread_self() -> usize;
                fn _exit(status: c_int) -> !;
            }
            let me = pthread_self();
            // Async-signal-safe reentrancy guard: a nested fault on the same thread while holding LOCK
            // would spin forever; abort immediately instead of deadlocking.
            if LOCK_OWNER.load(Acquire) == me { _exit(134); }
            let mark = 0u8;
            let here = &raw const mark as usize;
            // In the handler of a fault, the stack is another one.
            let ours = on_stack(here);
            loop {
                // A fault with the lock would wait for ever: what `f` needs of the stack comes before.
                let pages = (here - if ours { NEEDS } else { 0 }) / PAGE..=here / PAGE;
                if ours { for page in pages.clone() { touch((page * PAGE) as *mut u8); } }
                while LOCK.swap(true, Acquire) { std::hint::spin_loop(); }
                LOCK_OWNER.store(me, Release);
                let p = &mut *PAGER.0.get();
                if ours {
                    p.sp = here;
                    // Another thread may have taken one of them away.
                    if !pages.clone().all(|page| p.ready(page - p.base / PAGE)) {
                        LOCK_OWNER.store(0, Release);
                        LOCK.store(false, Release);
                        continue;
                    }
                }
                let r = f(p);
                LOCK_OWNER.store(0, Release);
                LOCK.store(false, Release);
                return r;
            }
        }

        /// Memory for the pager itself. The system gives it when it is used.
        unsafe fn room<T>(n: usize) -> *mut T {
            let at = mmap(null_mut(), n * std::mem::size_of::<T>(), 3, 0x4022, -1, 0);
            if at as isize == -1 { die("no addresses"); }
            at as *mut T
        }

        impl Pager {
            unsafe fn start(&mut self, region: usize, size: Size) {
                let most = available().unwrap_or(usize::MAX);
                // The system has a limit of parts of memory: here, a page and what is before it can be two.
                let parts = std::fs::read_to_string("/proc/sys/vm/max_map_count").ok().and_then(|n| n.trim().parse::<usize>().ok()).unwrap_or(65530);
                let parts = (parts / 2).saturating_sub(1000) * 10 / 7;
                let (pages, now) = match size {
                    // Of a small container, some is left for the rest.
                    Size::Target(n) => {
                        let n = n.min(most / 4 * 3);
                        let others = OTHERS.min(n / 5 * 2);
                        let n = ((n - others) / PAGE).min(parts).max(LEAST);
                        self.target = n * PAGE + others;
                        self.others = others;
                        (n, n.min(FIRST))
                    }
                    // The system would not refuse: it would end processes, of anybody, to have the memory.
                    Size::Pools(n) if n * POOL * PAGE > most => {
                        eprintln!("{n} memory pools are {} MB, and the system has {} MB available", n * 2, most >> 20);
                        std::process::exit(1);
                    }
                    Size::Pools(n) if n * POOL > parts => {
                        eprintln!("{n} memory pools need a bigger vm.max_map_count in the system: now {} can be used", parts / POOL);
                        std::process::exit(1);
                    }
                    Size::Pools(n) => (n * POOL, n * POOL),
                };
                self.base = region;
                self.most = pages - pages * 3 / 10;
                self.most_blocks = (pages - self.most) * PAGE / BLOCK;
                self.fd = memfd_create(c"kylix".as_ptr(), 1);
                let len = (pages * PAGE) as i64;
                let reserve = matches!(size, Size::Pools(_));
                if reserve { self.ready = self.most as u32; }
                if self.fd < 0 || (if reserve { fallocate(self.fd, 0, 0, len) } else { ftruncate(self.fd, len) }) < 0 { die("the system does not have that much"); }
                (self.places, self.frames, self.pools) = (room(PLACES), room(self.most.next_multiple_of(POOL)), room(self.most.div_ceil(GROUP)));
                (self.next, self.owner, self.copy, self.used) = (room(self.most_blocks), room(self.most_blocks), room(self.most_blocks), room(self.most_blocks));
                (self.scratch, self.table, self.window) = (room(4 * PAGE), room(1 << HASH), room(PAGE));
                self.store = mmap(null_mut(), self.most_blocks * BLOCK, 3, 1, self.fd, (self.most * PAGE) as i64);
                if self.store as isize == -1 { die("no addresses"); }
                self.open(now);
                if mprotect(region as *mut u8, REGION, 0) < 0 { die("cannot protect the region"); }
                catch_faults();
                REGION_AT.store(region, Relaxed);
            }

            /// Have so many more pages, 30% of them for compressed ones.
            unsafe fn open(&mut self, pages: usize) {
                let all = (self.active + self.blocks * BLOCK / PAGE + pages).min(self.most + self.most_blocks * BLOCK / PAGE);
                let packed = all * 3 / 10;
                let (active, blocks) = (all - packed, packed * PAGE / BLOCK);
                for f in (self.active..active).rev() {
                    *self.frames.add(f) = Frame { place: NOBODY, next: NOBODY, prev: NOBODY, used: false, armed: false, copy: NONE };
                    self.give_back(f as u32);
                }
                for b in (self.blocks..blocks).rev() { *self.owner.add(b) = NOBODY; self.put_block(b as u32); }
                (self.active, self.blocks) = (active, blocks);
                self.limit();
            }
            /// How much one call to the system may use: all of it must be there together.
            fn limit(&self) { MOST.store(((self.active - self.lost) * PAGE / 4).min(1 << 20), Relaxed); }

            /// A turn waited for a page: part of the budget is spent.
            fn wait(&mut self, ns: u64) {
                let turn = TURN.load(Relaxed);
                if turn != self.turn { (self.turn, self.waited) = (turn, 0); }
                let before = self.waited / WAIT;
                self.waited += ns;
                self.spent += (self.waited / WAIT - before) as u32;
            }

            /// Whether the budget ended, and then there are more pages. A new one starts at the same time.
            unsafe fn grow(&mut self) -> bool {
                let turns = TURN.load(Relaxed).wrapping_sub(self.since);
                let room = self.target.saturating_sub(self.taken()) / PAGE;
                if self.active == self.most || room < POOL / 32 || self.spent <= 1 + turns / TURNS { return false; }
                (self.since, self.spent) = (TURN.load(Relaxed), 0);
                self.open((self.active / 8).max(POOL / 4).min(room));
                self.grown += 1;
                true
            }

            /// The memory of the process: the pages, and what was not in them the last time.
            fn taken(&self) -> usize { (self.active - self.lost) * PAGE + self.blocks * BLOCK + self.others }

            /// The tables and libraries need more at times. Then there are less pages, until they need less.
            unsafe fn fit(&mut self, others: usize) {
                self.others = others;
                while self.gone != NOBODY && self.taken() + POOL / 32 * PAGE < self.target {
                    let f = self.gone;
                    self.gone = (*self.frames.add(f as usize)).next;
                    self.give_back(f);
                    self.lost -= 1;
                }
                self.limit();
                while self.target > 0 && self.taken() > self.target && self.active - self.lost > LEAST {
                    let f = self.frame();
                    let x = &mut *self.frames.add(f as usize);
                    (x.used, x.next) = (true, self.gone);
                    self.gone = f;
                    self.lost += 1;
                    self.limit();
                    // Free the memory of this part of the file (punch a hole, keep the size).
                    if fallocate(self.fd, 3, (f as usize * PAGE) as i64, PAGE as i64) < 0 { return; }
                }
            }

            fn at(&self, place: u32) -> *mut u8 { (self.base + place as usize * PAGE) as *mut u8 }
            unsafe fn entry(&self, place: u32) -> u64 { *self.places.add(place as usize) }
            /// Whether using a place is not a fault.
            unsafe fn ready(&self, place: usize) -> bool {
                let e = self.entry(place as u32);
                if kind(e) != ACTIVE { return false; }
                let f = &*self.frames.add(e as u32 as usize);
                !f.armed && f.copy == NONE
            }
            unsafe fn set(&mut self, place: u32, e: u64) { *self.places.add(place as usize) = e; }

            /// Put some pages of memory at an address, with what they have.
            unsafe fn show(&mut self, f: u32, n: usize, at: *mut u8, prot: c_int) {
                // The first time that there are many, the system gives only those that are used.
                let flags = if n == 1 || f + (n as u32) <= self.ready { 0x8011 } else { 0x11 };
                self.ready = self.ready.max(f + n as u32);
                if mmap(at, n * PAGE, prot, flags, self.fd, (f as usize * PAGE) as i64) != at { die("cannot map a page (see vm.max_map_count)"); }
            }
            /// Leave no memory in some places.
            unsafe fn hide(&self, place: u32, n: usize) {
                if mmap(self.at(place), n * PAGE, 0, 0x4032, -1, 0) != self.at(place) { die("cannot unmap a page"); }
            }

            unsafe fn give_back(&mut self, f: u32) {
                let x = &mut *self.frames.add(f as usize);
                (x.used, x.next, x.prev) = (false, self.free, NOBODY);
                if self.free != NOBODY { (*self.frames.add(self.free as usize)).prev = f; }
                self.free = f;
                self.free_len += 1;
            }
            unsafe fn unlink(&mut self, f: u32) {
                let x = *self.frames.add(f as usize);
                if x.prev == NOBODY { self.free = x.next; } else { (*self.frames.add(x.prev as usize)).next = x.next; }
                if x.next != NOBODY { (*self.frames.add(x.next as usize)).prev = x.prev; }
                self.free_len -= 1;
            }

            /// A free page of memory. If there is none, some are compressed.
            unsafe fn frame(&mut self) -> u32 {
                self.time += 1;
                // Some are watched all the time, so that what is in use is known before one has to go.
                if self.free_len < self.active / 8 && self.armed < self.active / 4 { self.arm(); }
                if self.free == NOBODY && !self.grow() { self.evict(); }
                let f = self.free;
                self.unlink(f);
                let old = std::mem::replace(&mut (*self.frames.add(f as usize)).place, NOBODY);
                if old != NOBODY { self.hide(old, 1); self.set(old, NONE); }
                f
            }

            /// Whether a place is of the part of the stack that stays.
            fn fixed(&self, place: u32) -> bool {
                let place = place as usize;
                if place < HEAP || place >= HEAP + STACK { return false; }
                let at = self.base + place * PAGE;
                (HEAP + STACK - place) * PAGE <= FIXED || at + PAGE + NEEDS > self.sp && at < self.sp + FIXED
            }

            /// The use of the next pool will be known from now on.
            unsafe fn arm(&mut self) {
                let pool = self.hand;
                self.hand = (pool + 1) % self.active.div_ceil(GROUP);
                let p = &mut *self.pools.add(pool);
                if p.armed > 0 { return; }
                (p.touches, p.since, p.second) = (0, self.time, self.seconds);
                // Neighbours are protected together.
                let (mut start, mut n) = (0, 0);
                for f in pool * GROUP..=(pool + 1) * GROUP {
                    let mut place = if f < (pool + 1) * GROUP && (*self.frames.add(f)).used { (*self.frames.add(f)).place } else { NOBODY };
                    if place != NOBODY && self.fixed(place) { place = NOBODY; }
                    if n > 0 && place != start + n {
                        if mprotect(self.at(start), n as usize * PAGE, 0) < 0 { die("cannot protect a page"); }
                        n = 0;
                    }
                    if place == NOBODY { continue; }
                    if n == 0 { start = place; }
                    n += 1;
                    (*self.frames.add(f)).armed = true;
                    p.armed += 1;
                }
                self.armed += p.armed as usize;
            }
            unsafe fn disarm(&mut self, f: u32) {
                (*self.frames.add(f as usize)).armed = false;
                let p = &mut *self.pools.add(f as usize / GROUP);
                p.armed -= 1;
                self.armed -= 1;
            }

            /// Compress pages of the pool with the least use, for the time that it was watched.
            unsafe fn evict(&mut self) {
                let now = self.time;
                let rate = |p: &Pool| (p.touches as u64 + 1, now.wrapping_sub(p.since) as u64 + 1);
                while self.free == NOBODY {
                let best = loop {
                    let watched = (0..self.active.div_ceil(GROUP)).map(|i| (i, *self.pools.add(i))).filter(|(_, p)| p.armed > 0);
                    match watched.min_by(|(_, a), (_, b)| { let ((a, x), (b, y)) = (rate(a), rate(b)); (a * y).cmp(&(b * x)) }) {
                        Some((i, _)) => break i,
                        None => self.arm(),
                    }
                };
                let mut n = 0;
                for f in best * GROUP..(best + 1) * GROUP {
                    let x = *self.frames.add(f);
                    if n == BATCH || !x.armed { continue; }
                    // The stack may be there now.
                    if self.fixed(x.place) { self.bring(x.place, true); } else { self.pack(f as u32); n += 1; }
                }
                }
            }

            unsafe fn pack(&mut self, f: u32) {
                let place = (*self.frames.add(f as usize)).place;
                let at = self.at(place);
                let last = (*self.pools.add(f as usize / GROUP)).second;
                let copy = std::mem::replace(&mut (*self.frames.add(f as usize)).copy, NONE);
                self.disarm(f);
                // Another thread could still be writing.
                if mprotect(at, PAGE, 1) < 0 { die("cannot protect a page"); }
                let (mut n, mut from, mut words) = (compress_words(at, self.scratch, self.words()), self.scratch, WORDS);
                if n > PAGE / 10 * 6 {
                    let other = self.scratch.add(2 * PAGE);
                    let m = compress(at, other, n.min(PAGE) - BLOCK, self.table);
                    if m > 0 { (n, from, words) = (m, other, 0); } else if n > PAGE - BLOCK { (n, from, words) = (PAGE, at, 0); }
                }
                let count = n.div_ceil(BLOCK);
                self.make_room(count);
                let (mut first, mut done) = (NOBODY, 0);
                // From the last to the first, to link them.
                for i in (0..count).rev() {
                    let b = self.spare;
                    self.spare = *self.next.add(b as usize);
                    *self.next.add(b as usize) = first;
                    let len = (n - i * BLOCK).min(BLOCK);
                    copy_nonoverlapping(from.add(i * BLOCK), self.block(b), len);
                    (first, done) = (b, done + len);
                }
                debug_assert_eq!(done, n);
                self.spare_len -= count;
                *self.owner.add(first as usize) = place;
                *self.used.add(first as usize) = last;
                *self.copy.add(first as usize) = if copy == NONE { NOBODY } else { copy as u32 };
                self.hide(place, 1);
                self.set(place, PACKED | words | (n as u64) << 32 | first as u64);
                (*self.frames.add(f as usize)).place = NOBODY;
                self.give_back(f);
                self.seen.packed += 1;
                self.seen.bytes += n as u64;
                if self.seconds - last >= LONG { self.write(first as usize); self.seen.direct += 1; }
            }

            /// The room of `scratch`: two pages, another for the second way to compress, and this.
            fn words(&self) -> *mut Words { unsafe { self.scratch.add(3 * PAGE) as *mut Words } }
            fn block(&self, b: u32) -> *mut u8 { unsafe { self.store.add(b as usize * BLOCK) } }
            unsafe fn put_block(&mut self, b: u32) {
                *self.next.add(b as usize) = self.spare;
                self.spare = b;
                self.spare_len += 1;
            }
            unsafe fn drop_chain(&mut self, first: u32) {
                *self.owner.add(first as usize) = NOBODY;
                let mut b = first;
                while b != NOBODY { let next = *self.next.add(b as usize); self.put_block(b); b = next; }
            }

            /// Free blocks for one more compressed page: the oldest ones go to the file.
            unsafe fn make_room(&mut self, count: usize) {
                while self.spare_len < count {
                    let mut b = self.swap_hand;
                    while *self.owner.add(b) == NOBODY { b = (b + 1) % self.blocks; }
                    self.swap_hand = (b + 1) % self.blocks;
                    self.write(b);
                }
            }

            /// Once a second. What was not used for long goes to the file now, a part each time, so
            /// that it is not in the way when memory is short.
            unsafe fn second(&mut self) -> Option<(u64, u64, usize)> {
                self.seconds += 1;
                let mut n = 0;
                for b in 0..self.blocks {
                    if self.spare_len >= self.blocks / 2 { break; }
                    if *self.owner.add(b) == NOBODY || self.seconds - *self.used.add(b) < LONG { continue; }
                    self.write(b);
                    n += 1;
                }
                self.seen.direct += n;
                self.tidy(32, 3);
                // What a deep recursion used of the stack.
                let end = (self.sp.saturating_sub(self.base) / PAGE).saturating_sub(FIXED / PAGE) as u32;
                if self.deepest < end && end as usize >= HEAP {
                    for place in self.deepest..end { if self.entry(place) != NONE { self.release(place, false); } }
                    self.hide(self.deepest, (end - self.deepest) as usize);
                    self.deepest = end;
                }
                // Warn once if paging pauses consume most of the time for two consecutive seconds (#149).
                let dt = self.seen.total.saturating_sub(self.last_total);
                let dp = self.seen.pauses.saturating_sub(self.last_pauses);
                self.last_total = self.seen.total;
                self.last_pauses = self.seen.pauses;
                if self.target > 0 && !self.thrash_warned {
                    if dt >= 500_000_000 {
                        self.thrash_streak = self.thrash_streak.saturating_add(1);
                        if self.thrash_streak >= 2 {
                            self.thrash_warned = true;
                            return Some((dt / 1_000_000, dp, self.target));
                        }
                    } else {
                        self.thrash_streak = 0;
                    }
                }
                None
            }

            /// Pages that change leave holes in the file. The ones that are still needed of some parts go to
            /// another place together, and those parts are free. Some each second, and one for each part that is
            /// written if the file has 3 times what is needed: then it goes as fast as the holes are made.
            unsafe fn tidy(&mut self, most: usize, halves: usize) {
                if self.disk.fd < 0 { return; }
                for _ in 0..most {
                    let Some(part) = self.disk.worst(halves) else { return };
                    let from = self.disk.buffers.add(BUFFERS * PART + PAGE + SECTOR);
                    if pread(self.disk.fd, from, PART, part as i64 * PART as i64) != PART as isize { die("cannot read the file"); }
                    let mut at = 0;
                    while at < PART && *self.disk.live.add(part as usize) > 0 {
                        let [place, n] = *(from.add(at) as *const [u32; 2]);
                        if n == 0 { break; }
                        let (old, n) = (part * (PART / UNIT) as u32 + (at / UNIT) as u32, n as usize);
                        // Who has it there: the entry, the compressed page, or the one in use that did not change.
                        let e = self.entry(place);
                        let who: *mut u32 = match kind(e) {
                            DISK => self.places.add(place as usize) as *mut u32,
                            PACKED => self.copy.add(e as u32 as usize),
                            ACTIVE if (*self.frames.add(e as u32 as usize)).copy != NONE => &raw mut (*self.frames.add(e as u32 as usize)).copy as *mut u32,
                            _ => null_mut(),
                        };
                        if !who.is_null() && *who == old {
                            let (to, new) = self.disk.add(place, n);
                            copy_nonoverlapping(from.add(at + HEAD), to, n);
                            *who = new;
                            self.disk.free(old, n);
                            self.seen.moved += 1;
                        }
                        at += units(n) * UNIT;
                    }
                }
            }

            /// Move a compressed page to the file, if it is not there already.
            unsafe fn write(&mut self, first: usize) {
                let place = *self.owner.add(first);
                let e = self.entry(place);
                let (mut slot, mut full) = (*self.copy.add(first), false);
                if slot == NOBODY {
                    self.disk.open();
                    let before = self.disk.has[self.disk.filling];
                    let (to, at) = self.disk.add(place, size(e));
                    self.gather(first as u32, size(e), to);
                    slot = at;
                    full = self.disk.has[self.disk.filling] != before;
                    self.seen.written += 1;
                }
                self.set(place, DISK | e & (WORDS | 0xff_ffff << 32) | slot as u64);
                self.drop_chain(first as u32);
                if full { self.tidy(1, 6); }
            }

            unsafe fn gather(&self, first: u32, n: usize, to: *mut u8) {
                let (mut b, mut at) = (first, 0);
                while at < n { copy_nonoverlapping(self.block(b), to.add(at), BLOCK.min(n - at)); at += BLOCK; b = *self.next.add(b as usize); }
            }

            /// Uncompress the page of an entry.
            unsafe fn fill(&mut self, e: u64, to: *mut u8) {
                let (n, input) = (size(e), self.scratch);
                if kind(e) == PACKED { self.gather(e as u32, n, input); } else {
                    self.seen.read += 1;
                    self.disk.read(e as u32, input, n);
                }
                if e & WORDS != 0 { uncompress_words(input, to, self.words()); } else if n == PAGE { copy_nonoverlapping(input, to, PAGE); } else { uncompress(input, n, to); }
            }

            /// Make a place ready to use, with its content.
            unsafe fn bring(&mut self, place: u32, write: bool) {
                FAULTS.fetch_add(1, Relaxed);
                // The system writes to the stack in many calls, so it is always ready for that.
                let stack = place as usize >= HEAP && (place as usize) < HEAP + STACK;
                let write = write || stack;
                if stack { self.deepest = self.deepest.min(place); }
                let mut e = self.entry(place);
                let f = match kind(e) {
                    ACTIVE => {
                        let f = e as u32;
                        // If it is not armed and has no copy, another thread was here before.
                        let x = &mut *self.frames.add(f as usize);
                        let (armed, copy) = (x.armed, x.copy);
                        if write { x.copy = NONE; self.discard(copy); }
                        if armed || write && copy != NONE {
                            if mprotect(self.at(place), PAGE, if write || copy == NONE { 3 } else { 1 }) < 0 { die("cannot protect a page"); }
                        }
                        if armed {
                            (*self.pools.add(f as usize / GROUP)).touches += 1;
                            self.disarm(f);
                            self.seen.touched += 1;
                        }
                        return;
                    }
                    KEPT => { let f = e as u32; self.unlink(f); f }
                    _ => {
                        let start = Instant::now();
                        let f = self.frame();
                        // Making room could have moved it.
                        e = self.entry(place);
                        if e == NONE { self.show(f, 1, self.at(place), 3); } else {
                            self.show(f, 1, self.window, 3);
                            self.fill(e, self.window);
                            // If it is in the file, it does not have to go there again until it changes.
                            let mut copy = if kind(e) == DISK { e } else { NONE };
                            if kind(e) == PACKED {
                                let slot = std::mem::replace(&mut *self.copy.add(e as u32 as usize), NOBODY);
                                if slot != NOBODY { copy = DISK | e & (WORDS | 0xff_ffff << 32) | slot as u64; }
                                self.drop_chain(e as u32);
                            }
                            if write || copy != NONE && self.disk.sparse(copy as u32) { self.discard(copy); copy = NONE; }
                            self.show(f, 1, self.at(place), if copy == NONE { 3 } else { 1 });
                            (*self.frames.add(f as usize)).copy = copy;
                            self.seen.unpacked += 1;
                        }
                        let ns = start.elapsed().as_nanos() as u64;
                        let seen = &mut self.seen;
                        (seen.pauses, seen.longest, seen.total) = (seen.pauses + 1, seen.longest.max(ns), seen.total + ns);
                        self.wait(ns);
                        f
                    }
                };
                let x = &mut *self.frames.add(f as usize);
                (x.place, x.used) = (place, true);
                self.set(place, ACTIVE | f as u64);
            }

            /// Nobody needs the compressed page of an entry.
            unsafe fn discard(&mut self, e: u64) {
                match kind(e) {
                    PACKED => {
                        let slot = *self.copy.add(e as u32 as usize);
                        if slot != NOBODY { self.disk.free(slot, size(e)); }
                        self.drop_chain(e as u32);
                    }
                    DISK => self.disk.free(e as u32, size(e)),
                    _ => {}
                }
            }

            /// The page of a place is empty.
            unsafe fn release(&mut self, place: u32, keep: bool) {
                let e = self.entry(place);
                if kind(e) == ACTIVE {
                    let f = e as u32;
                    let armed = (*self.frames.add(f as usize)).armed;
                    let copy = std::mem::replace(&mut (*self.frames.add(f as usize)).copy, NONE);
                    self.discard(copy);
                    if armed { self.disarm(f); }
                    self.give_back(f);
                    if keep && !armed && copy == NONE { return self.set(place, KEPT | f as u64); }
                    (*self.frames.add(f as usize)).place = NOBODY;
                    if keep { self.hide(place, 1); }
                } else { self.discard(e); }
                self.set(place, NONE);
            }

        }

        // ---- faults

        /// As the system has it.
        #[repr(C)]
        struct Action { handler: usize, mask: [u64; 16], flags: c_int, restorer: usize }
        static mut BEFORE: Action = Action { handler: 0, mask: [0; 16], flags: 0, restorer: 0 };

        unsafe fn catch_faults() {
            let new = Action { handler: fault as extern "C" fn(c_int, *const c_void, *const c_void) as usize, mask: [u64::MAX; 16], flags: 0x0800_0004, restorer: 0 };
            sigaction(11, &new, &raw mut BEFORE);
        }

        extern "C" fn fault(signal: c_int, info: *const c_void, context: *const c_void) {
            // SAFETY: the address of the fault is at the byte 16. What is not ours goes to the handler
            // of Rust, that explains a stack overflow, or to the system.
            unsafe {
                let address = *(info.byte_add(16) as *const usize);
                let errno = *__errno_location();
                let place = address.wrapping_sub(REGION_AT.load(Relaxed)) / PAGE;
                if place < PLACES {
                    // Of other processors it is not known here, and writing may be a second fault.
                    let write = cfg!(target_arch = "x86_64") && *(context as *const usize).add(24) & 2 != 0;
                    let sp = *(context as *const usize).add(if cfg!(target_arch = "aarch64") { 54 } else { 20 });
                    locked(|p| { if on_stack(sp) { p.sp = sp; } p.bring(place as u32, write) });
                    *__errno_location() = errno;
                } else if BEFORE.handler > 1 {
                    let before: extern "C" fn(c_int, *const c_void, *const c_void) = std::mem::transmute(BEFORE.handler);
                    before(signal, info, context);
                } else { sigaction(11, &raw const BEFORE, null_mut()); }
            }
        }

        // ---- the file, with io_uring if the system lets us

        const BUFFERS: usize = 6;
        const QUEUE: usize = 8;
        const SECTOR: usize = 4096;
        /// The most parts of the file.
        const PARTS: usize = (UNIT << 32) / PART;
        const SQES: i64 = 0x1000_0000;

        /// Parts of the file that may be free and still take disk.
        const SPARE: u32 = 256;

        /// What is before each page in the file: its place in memory and its size.
        const HEAD: usize = 8;
        fn units(n: usize) -> usize { (HEAD + n).div_ceil(UNIT) }

        struct Disk {
            fd: c_int,
            ring: c_int,
            sq: *mut u8,
            cq: *mut u8,
            entries: *mut u64,
            /// Where the fields of the rings are.
            off: [u32; 18],
            /// Some parts of the file in memory: which ones, whether they are being written, and when each
            /// one was used. One is being filled, up to a point.
            buffers: *mut u8,
            has: [u32; BUFFERS],
            going: [bool; BUFFERS],
            /// Parts of the last pages that were read alone.
            missed: [u32; QUEUE],
            last: [u32; BUFFERS],
            time: u32,
            filling: usize,
            filled: usize,
            /// How many units of each part are needed, and of all of them. The free ones are linked by `after`.
            live: *mut u16,
            needed: usize,
            /// Where to look for parts that are nearly empty.
            hand: u32,
            after: *mut u32,
            free: u32,
            free_len: u32,
            end: u32,
        }

        impl Disk {
            unsafe fn open(&mut self) {
                if self.fd >= 0 { return; }
                let dir = getenv(c"KYLIX_SWAP".as_ptr());
                let dir = if dir.is_null() { c"/var/tmp" } else { CStr::from_ptr(dir) };
                // O_TMPFILE | O_RDWR | O_CLOEXEC: a file without a name, that ends with the process.
                let direct = if cfg!(target_arch = "aarch64") { 0x10000 } else { 0x4000 };
                let nameless = if cfg!(target_arch = "aarch64") { 0x404000 } else { 0x410000 } | 0x80002;
                for flags in [nameless | direct, nameless] {
                    self.fd = open(dir.as_ptr(), flags, 0o600);
                    if self.fd >= 0 { break; }
                }
                if self.fd < 0 {
                    // The same in two steps, where the file system does not have it.
                    let mut name = [0u8; 512];
                    let _ = std::io::Write::write_fmt(&mut &mut name[..511], format_args!("{}/kylix-{}", dir.to_str().unwrap_or("/var/tmp"), std::process::id()));
                    for flags in [direct, 0] {
                        self.fd = open(name.as_ptr().cast(), 0x800c2 | flags, 0o600);
                        unlink(name.as_ptr().cast());
                        if self.fd >= 0 { break; }
                    }
                }
                if self.fd < 0 { die("all of them are full, and there is no file for the rest (KYLIX_SWAP=directory)"); }
                (self.buffers, self.live, self.after) = (room(BUFFERS * PART + PAGE + SECTOR + PART), room(PARTS), room(PARTS));
                self.start_ring();
            }

            unsafe fn start_ring(&mut self) {
                let mut p = [0u32; 30];
                let ring = syscall(425, 2 * QUEUE, p.as_mut_ptr()) as c_int;
                // Containers often forbid it. The first feature is one mapping for both rings.
                if ring < 0 || p[5] & 1 == 0 { return; }
                self.off.copy_from_slice(&[&p[10..19], &p[20..29]].concat_array());
                let len = (p[10 + 6] as usize + p[0] as usize * 4).max(p[20 + 5] as usize + p[1] as usize * 16);
                self.sq = mmap(null_mut(), len, 3, 0x8001, ring, 0);
                self.entries = mmap(null_mut(), p[0] as usize * 64, 3, 0x8001, ring, SQES) as *mut u64;
                if self.sq as isize == -1 || self.entries as isize == -1 { return; }
                self.cq = self.sq;
                self.ring = ring;
            }

            unsafe fn sq(&self, field: usize) -> *mut u32 { self.sq.add(self.off[field] as usize) as *mut u32 }
            unsafe fn cq(&self, field: usize) -> *mut u32 { self.cq.add(self.off[9 + field] as usize) as *mut u32 }

            /// A buffer for another part of the file: the one that was not used for the longest time.
            unsafe fn buffer(&mut self) -> usize {
                loop {
                    let old = (0..BUFFERS).filter(|i| *i != self.filling && !self.going[*i]).min_by_key(|i| self.last[*i]);
                    if let Some(i) = old { return i; }
                    self.finished(true);
                }
            }

            /// Where to write a compressed page, and its place in the file. Before it go its place in memory and its size.
            unsafe fn add(&mut self, page: u32, n: usize) -> (*mut u8, u32) {
                if self.filled + units(n) * UNIT > PART {
                    if self.filled < PART { self.buffers.add(self.filling * PART + self.filled).write_bytes(0, UNIT); }
                    let last = self.has[self.filling];
                    if last != NOBODY && *self.live.add(last as usize) == 0 { self.give_back(self.filling as u32, last); }
                    else if self.filled < PART || last != NOBODY { self.write(self.filling); }
                    let i = self.buffer();
                    self.filling = i;
                    self.has[i] = self.part();
                    self.filled = 0;
                }
                let (i, at) = (self.filling, self.filled);
                *self.live.add(self.has[i] as usize) += units(n) as u16;
                self.needed += units(n);
                self.filled = at + units(n) * UNIT;
                let to = self.buffers.add(i * PART + at);
                *(to as *mut [u32; 2]) = [page, n as u32];
                (to.add(HEAD), (self.has[i] as usize * (PART / UNIT) + at / UNIT) as u32)
            }

            /// Start to write a buffer. What it has can still be read from it.
            unsafe fn write(&mut self, i: usize) {
                self.finished(false);
                let (from, to) = (self.buffers.add(i * PART), self.has[i] as usize * PART);
                self.time += 1;
                self.last[i] = self.time;
                if self.ring < 0 {
                    if pwrite(self.fd, from, PART, to as i64) != PART as isize { die("cannot write to the file"); }
                    if *self.live.add(self.has[i] as usize) == 0 { self.give_back(i as u32, self.has[i]); }
                    return;
                }
                self.going[i] = true;
                let tail = *self.sq(1);
                let at = tail & *self.sq(2);
                let e = self.entries.add(at as usize * 8);
                e.write_bytes(0, 8);
                // A write (23), of a buffer.
                *e = 23 | (self.fd as u64) << 32;
                *e.add(1) = to as u64;
                *e.add(2) = from as u64;
                *e.add(3) = PART as u64;
                *e.add(4) = i as u64;
                *self.sq(6).add(at as usize) = at;
                AtomicU32::from_ptr(self.sq(1)).store(tail.wrapping_add(1), Release);
                self.enter(0);
            }

            /// Submit what was added, and wait for `min` answers.
            unsafe fn enter(&mut self, min: u32) {
                loop {
                    let new = (*self.sq(1)).wrapping_sub(AtomicU32::from_ptr(self.sq(0)).load(Acquire));
                    if new == 0 && (min == 0 || self.answers() > 0) { return; }
                    if syscall(426, self.ring, new, min, (min > 0) as c_int, null::<u8>(), 0usize) >= 0 { return; }
                    if !matches!(*__errno_location(), 4 | 11 | 16) { die("io_uring"); }
                }
            }

            /// Take note of the writes that ended, or wait for one.
            unsafe fn finished(&mut self, wait: bool) {
                if self.ring < 0 { return; }
                if wait { self.enter(1); }
                while let Some((i, result)) = self.done() {
                    let i = i as usize;
                    if result != PART as i32 {
                        *__errno_location() = if result < 0 { -result } else { 28 };
                        die("cannot write to the file");
                    }
                    self.going[i] = false;
                    if *self.live.add(self.has[i] as usize) == 0 { self.give_back(i as u32, self.has[i]); }
                }
            }

            unsafe fn answers(&self) -> u32 { AtomicU32::from_ptr(self.cq(1)).load(Acquire).wrapping_sub(*self.cq(0)) }

            /// The next answer: its number and its result.
            unsafe fn done(&mut self) -> Option<(u64, i32)> {
                if self.answers() == 0 { return None; }
                let head = *self.cq(0);
                let e = (self.cq(5) as *const u64).add(((head & *self.cq(2)) * 2) as usize);
                let answer = (*e, *e.add(1) as i32);
                AtomicU32::from_ptr(self.cq(0)).store(head.wrapping_add(1), Release);
                Some(answer)
            }

            /// A compressed page. If another one of its part was needed a short time ago, the whole part is
            /// read and stays in memory for some time: pages that left together may be needed together.
            unsafe fn read(&mut self, place: u32, to: *mut u8, n: usize) {
                let (part, at) = (place / (PART / UNIT) as u32, place as usize % (PART / UNIT) * UNIT + HEAD);
                let i = self.has.iter().position(|h| *h == part);
                if i.is_none() && !self.missed.contains(&part) {
                    self.missed[self.time as usize % QUEUE] = part;
                    self.time += 1;
                    // Of a disk without its cache, only whole sectors.
                    let (from, end, buffer) = (at & !(SECTOR - 1), (at + n).next_multiple_of(SECTOR), self.buffers.add(BUFFERS * PART));
                    if pread(self.fd, buffer, end - from, (part as usize * PART + from) as i64) != (end - from) as isize { die("cannot read the file"); }
                    return copy_nonoverlapping(buffer.add(at - from), to, n);
                }
                let i = i.unwrap_or_else(|| {
                    let i = self.buffer();
                    self.has[i] = NOBODY;
                    if pread(self.fd, self.buffers.add(i * PART), PART, part as i64 * PART as i64) != PART as isize { die("cannot read the file"); }
                    self.has[i] = part;
                    i
                });
                self.time += 1;
                self.last[i] = self.time;
                copy_nonoverlapping(self.buffers.add(i * PART + at), to, n);
            }

            /// A part of the file that nobody needs.
            unsafe fn part(&mut self) -> u32 {
                let part = self.free;
                if part != NOBODY { (self.free, self.free_len) = (*self.after.add(part as usize), self.free_len - 1); return part; }
                self.end += 1;
                if self.end as usize >= PARTS { die("the file is too big"); }
                self.end - 1
            }
            /// Nobody needs the page in a place, with this size.
            unsafe fn free(&mut self, place: u32, n: usize) {
                let part = place / (PART / UNIT) as u32;
                let live = &mut *self.live.add(part as usize);
                *live -= units(n) as u16;
                self.needed -= units(n);
                if *live > 0 { return; }
                match self.has.iter().position(|h| *h == part) {
                    // It gets more, or it is free when it is written.
                    Some(i) if i == self.filling || self.going[i] => {}
                    Some(i) => self.give_back(i as u32, part),
                    None => self.give_back(NOBODY, part),
                }
            }
            unsafe fn give_back(&mut self, buffer: u32, part: u32) {
                if buffer != NOBODY { self.has[buffer as usize] = NOBODY; }
                *self.after.add(part as usize) = self.free;
                self.free = part;
                self.free_len += 1;
                // After it was much larger, the disk has its room again: a hole (2), and the same size (1).
                if self.free_len > SPARE { fallocate(self.fd, 3, part as i64 * PART as i64, PART as i64); }
            }
            /// Whether little of the part of this one is needed, so that it should become free.
            unsafe fn sparse(&self, place: u32) -> bool { *self.live.add(place as usize / (PART / UNIT)) < (PART / UNIT / 4) as u16 }

            /// The part with the least in use of the next ones, when the file has more than `halves` / 2 times what is needed.
            unsafe fn worst(&mut self, halves: usize) -> Option<u32> {
                let taken = (self.end - self.free_len).saturating_sub(SPARE / 2) as usize;
                if taken * (PART / UNIT) * 2 <= halves * self.needed { return None; }
                let mut best = (PART as u16 / UNIT as u16 / 5 * 3, NOBODY);
                for i in 0..self.end {
                    if i >= 64 && best.1 != NOBODY { break; }
                    self.hand = if self.hand + 1 >= self.end { 0 } else { self.hand + 1 };
                    let live = *self.live.add(self.hand as usize);
                    if live > 0 && live < best.0 && !self.has.contains(&self.hand) { best = (live, self.hand); }
                }
                (best.1 != NOBODY).then_some(best.1)
            }
        }

        trait ConcatArray { fn concat_array(&self) -> [u32; 18]; }
        impl ConcatArray for [&[u32]; 2] {
            fn concat_array(&self) -> [u32; 18] { std::array::from_fn(|i| self[i / 9][i % 9]) }
        }

        // ---- compression by words: most pages have terms, code and pointers. Each word of 8 bytes has a
        // code of 4 bits, that says how it is like the ones before, and then what is different.

        /// The words seen last, by all their bits and by the highest ones. The stack for the faults has no
        /// room for it.
        struct Words { all: [u64; 64], high: [u64; 64], one: u64, two: u64 }
        impl Words {
            #[inline(always)]
            fn slot(x: u64) -> usize { (x.wrapping_mul(0x9E37_79B9_7F4A_7C15) >> 58) as usize }
            #[inline(always)]
            fn add(&mut self, x: u64) {
                self.all[Self::slot(x)] = x;
                self.high[Self::slot(x >> 24)] = x;
                (self.two, self.one) = (self.one, x);
            }
        }

        /// The size of a page compressed. It may be more than that of the page.
        unsafe fn compress_words(from: *const u8, to: *mut u8, w: *mut Words) -> usize {
            w.write_bytes(0, 1);
            let (w, mut out) = (&mut *w, to.add(PAGE / 16));
            let mut codes = 0u8;
            for i in 0..PAGE / 8 {
                let x = *(from as *const u64).add(i);
                let (a, h) = (Words::slot(x), Words::slot(x >> 24));
                let (high, near) = (w.high[h], x.wrapping_sub(w.two).wrapping_add(0x8000));
                let (code, rest, len) = if x == 0 { (0, 0, 0) } else if x == w.two { (1, 0, 0) } else if x == w.one { (2, 0, 0) }
                    else if x < 1 << 8 { (3, x, 1) } else if w.all[a] == x { (6, a as u64, 1) }
                    else if x < 1 << 16 { (4, x, 2) } else if near < 1 << 16 { (7, near, 2) }
                    else if high >> 16 == x >> 16 { (9, h as u64 | (x & 0xffff) << 8, 3) } else if high >> 24 == x >> 24 { (8, h as u64 | (x & 0xff_ffff) << 8, 4) }
                    else if x < 1 << 24 { (5, x, 3) } else if x >> 32 == w.two >> 32 { (12, x, 4) } else if x as u32 == w.two as u32 { (13, x >> 32, 4) }
                    else if x as u32 == 0 { (14, x >> 32, 4) } else if x < 1 << 32 { (11, x, 4) } else if x < 1 << 48 { (10, x, 6) } else { (15, x, 8) };
                (out as *mut u64).write_unaligned(rest);
                out = out.add(len);
                if i & 1 == 0 { codes = code; } else { *to.add(i / 2) = codes | code << 4; }
                w.add(x);
            }
            out.offset_from(to) as usize
        }

        unsafe fn uncompress_words(from: *const u8, to: *mut u8, w: *mut Words) {
            w.write_bytes(0, 1);
            let (w, mut at) = (&mut *w, from.add(PAGE / 16));
            for i in 0..PAGE / 8 {
                let v = (at as *const u64).read_unaligned();
                let (x, len) = match *from.add(i / 2) >> ((i & 1) * 4) & 15 {
                    0 => (0, 0), 1 => (w.two, 0), 2 => (w.one, 0), 3 => (v & 0xff, 1), 4 => (v & 0xffff, 2), 5 => (v & 0xff_ffff, 3),
                    6 => (w.all[v as u8 as usize], 1), 7 => (w.two.wrapping_add(v & 0xffff).wrapping_sub(0x8000), 2),
                    8 => (w.high[v as u8 as usize] >> 24 << 24 | v >> 8 & 0xff_ffff, 4), 9 => (w.high[v as u8 as usize] >> 16 << 16 | v >> 8 & 0xffff, 3),
                    10 => (v & 0xffff_ffff_ffff, 6), 11 => (v & 0xffff_ffff, 4), 12 => (w.two >> 32 << 32 | v & 0xffff_ffff, 4), 13 => (v << 32 | w.two & 0xffff_ffff, 4), 14 => (v << 32, 4),
                    _ => (v, 8),
                };
                at = at.add(len);
                *(to as *mut u64).add(i) = x;
                w.add(x);
            }
        }

        // ---- compression of the other pages, as those with text: the format of LZ4 blocks

        const HASH: usize = 11;

        /// The size of a page compressed, or 0 if it is more than `limit`.
        unsafe fn compress(from: *const u8, to: *mut u8, limit: usize, table: *mut u32) -> usize {
            let word = |i: usize| (from.add(i) as *const u64).read_unaligned();
            table.write_bytes(0, 1 << HASH);
            let (mut i, mut start, mut out) = (1, 0, 0);
            let mut emit = |start: usize, end: usize, matched: usize, distance: usize| {
                let n = end - start;
                if out + n + n / 255 + matched / 255 + 8 > limit { return None; }
                let token = out;
                out += 1;
                let mut long = |mut n: usize| if n >= 15 { n -= 15; while n >= 255 { *to.add(out) = 255; out += 1; n -= 255; } *to.add(out) = n as u8; out += 1; };
                long(n);
                copy_nonoverlapping(from.add(start), to.add(out), n);
                out += n;
                if matched == 0 { *to.add(token) = (n.min(15) << 4) as u8; return Some(out); }
                (to.add(out) as *mut u16).write_unaligned((distance as u16).to_le());
                out += 2;
                let mut long = |mut n: usize| if n >= 15 { n -= 15; while n >= 255 { *to.add(out) = 255; out += 1; n -= 255; } *to.add(out) = n as u8; out += 1; };
                long(matched - 4);
                *to.add(token) = (n.min(15) << 4 | (matched - 4).min(15)) as u8;
                Some(out)
            };
            while i + 12 < PAGE {
                let x = word(i);
                let slot = table.add(((x << 24).wrapping_mul(889_523_592_379) >> (64 - HASH)) as usize);
                let mut old = std::mem::replace(&mut *slot, i as u32) as usize;
                if i - old > 0xffff || word(old) as u32 != x as u32 { i += 1 + ((i - start) >> 6); continue; }
                while i > start && old > 0 && *from.add(i - 1) == *from.add(old - 1) { i -= 1; old -= 1; }
                let mut n = 4;
                while i + n + 8 <= PAGE {
                    let diff = word(i + n) ^ word(old + n);
                    if diff != 0 { n += diff.trailing_zeros() as usize / 8; break; }
                    n += 8;
                }
                if emit(start, i, n, i - old).is_none() { return 0; }
                i += n;
                start = i;
            }
            emit(start, PAGE, 0, 0).unwrap_or(0)
        }

        unsafe fn uncompress(from: *const u8, len: usize, to: *mut u8) {
            let (mut i, mut out) = (0, 0);
            loop {
                let token = *from.add(i);
                i += 1;
                let mut length = |n: u8| {
                    let mut n = n as usize;
                    if n == 15 { loop { let b = *from.add(i); i += 1; n += b as usize; if b < 255 { break; } } }
                    n
                };
                let n = length(token >> 4);
                copy_nonoverlapping(from.add(i), to.add(out), n);
                i += n;
                out += n;
                if i >= len { return; }
                let old = to.add(out - u16::from_le((from.add(i) as *const u16).read_unaligned()) as usize);
                i += 2;
                let mut length = |n: u8| {
                    let mut n = n as usize;
                    if n == 15 { loop { let b = *from.add(i); i += 1; n += b as usize; if b < 255 { break; } } }
                    n
                };
                let n = length(token & 15) + 4;
                let end = to.add(out + n);
                // What is repeated gets longer with each copy.
                while to.add(out) < end {
                    let part = (to.add(out).offset_from(old) as usize).min(end.offset_from(to.add(out)) as usize);
                    copy_nonoverlapping(old, to.add(out), part);
                    out += part;
                }
            }
        }

        // ---- calls to the system: it does not bring the pages, so they have to be there before.
        // These names go before the ones of the C library, also for the standard library of Rust.

        /// Bring all the memory that a call will use. The result is the count of faults then.
        unsafe fn ready(parts: impl Fn(&dyn Fn(*const u8, usize))) -> u32 {
            let region = REGION_AT.load(Relaxed);
            if region == 1 << 63 { return FAULTS.load(Relaxed); }
            let here = &raw const region as usize;
            for _ in 0..100 {
                let faults = FAULTS.load(Relaxed);
                if on_stack(here) {
                    // What the callers have there, and what the call uses.
                    let end = (here + FIXED).min(region + (HEAP + STACK) * PAGE - 1);
                    for page in (here - FIXED) / PAGE..=end / PAGE { self::touch((page * PAGE) as *mut u8); }
                }
                parts(&|at, len| {
                    if len == 0 || (at as usize).wrapping_sub(region) >= REGION { return; }
                    let mut i = at as usize & !(PAGE - 1);
                    while i < at as usize + len { self::touch(i.max(at as usize) as *mut u8); i += PAGE; }
                });
                // Bringing one may have taken another away.
                if FAULTS.load(Relaxed) == faults { return faults; }
            }
            FAULTS.load(Relaxed)
        }
        unsafe fn text(touch: &dyn Fn(*const u8, usize), s: *const c_char) { if !s.is_null() { touch(s.cast(), 1); touch(s.cast(), CStr::from_ptr(s).count_bytes() + 1); } }
        unsafe fn texts(touch: &dyn Fn(*const u8, usize), mut list: *const *const c_char) {
            while !list.is_null() && !(*list).is_null() { text(touch, *list); touch(list.cast(), 16); list = list.add(1); }
        }

        /// Where the address of the other side goes, and its length.
        unsafe fn name(touch: &dyn Fn(*const u8, usize), a: B, len: B) { touch(len, 4); if !len.is_null() { touch(a, *(len as *const u32) as usize); } }

        /// Bring the first parts of a call, and how many they are: those that are not too much together.
        unsafe fn parts(v: *const Part, n: c_int, touch: &dyn Fn(*const u8, usize)) -> c_int {
            let mut all = 0;
            for i in 0..n {
                let p = &*v.add(i as usize);
                all += p.len;
                if i > 0 && all > MOST.load(Relaxed) { return i; }
                touch(p.base, some(p.len));
                if some(p.len) < p.len { return i + 1; }
            }
            n
        }

        #[repr(C)]
        struct Msg {
            name: B, namelen: u32, _p0: u32,
            iov: *const Part, iovlen: usize,
            control: B, controllen: usize,
            flags: c_int, _p1: c_int,
        }
        unsafe fn msg(touch: &dyn Fn(*const u8, usize), m: *const Msg) {
            if m.is_null() { return; }
            touch(m.cast(), std::mem::size_of::<Msg>());
            let h = &*m;
            if !h.name.is_null() { touch(h.name, h.namelen as usize); }
            if !h.control.is_null() { touch(h.control, h.controllen); }
            if !h.iov.is_null() {
                touch(h.iov.cast(), h.iovlen * std::mem::size_of::<Part>());
                for i in 0..h.iovlen {
                    let p = &*h.iov.add(i);
                    touch(p.base, p.len);
                }
            }
        }

        macro_rules! calls {
            ($(fn $name:ident($($a:ident: $t:ty),*) -> $r:ty { $($body:tt)* })*) => { $(
                #[no_mangle]
                #[allow(suspicious_runtime_symbol_definitions)]
                unsafe extern "C" fn $name($($a: $t),*) -> $r {
                    static REAL: AtomicUsize = AtomicUsize::new(0);
                    let mut real = REAL.load(Relaxed);
                    if real == 0 {
                        real = dlsym(-1isize as *mut c_void, concat!(stringify!($name), "\0").as_ptr().cast()) as usize;
                        REAL.store(real, Relaxed);
                    }
                    let real: unsafe extern "C" fn($($t),*) -> $r = std::mem::transmute(real);
                    calls!(@ real, $($body)*)
                }
            )* };
            // The new process uses the memory of this one until it has its own: nothing is taken away before.
            (@ $real:ident, held |$touch:ident| $ready:expr; $($arg:expr),*) => { loop {
                let faults = ready(|$touch| $ready);
                if let Some(r) = locked(|_| (FAULTS.load(Relaxed) == faults).then(|| $real($($arg),*))) { return r; }
            } };
            (@ $real:ident, |$touch:ident| $ready:expr; $($arg:expr),*) => {{ ready(|$touch| $ready); $real($($arg),*) }};
        }
        type B = *const u8;
        type C = *const c_char;
        extern "C" { fn posix_spawnattr_getflags(attr: B, flags: *mut i16) -> c_int; fn posix_spawnattr_setflags(attr: B, flags: i16) -> c_int; }
        /// Each program has its own session, as with erl_child_setup: a Ctrl+C in the terminal is not for it.
        unsafe fn session(attr: B) -> B {
            let mut flags = 0;
            if !attr.is_null() && posix_spawnattr_getflags(attr, &mut flags) == 0 { posix_spawnattr_setflags(attr, flags | 0x80); }
            attr
        }
        #[no_mangle]
        unsafe extern "C" fn preadv64v2(fd: c_int, v: *const Part, n: c_int, at: i64, flags: c_int) -> isize {
            static REAL: AtomicUsize = AtomicUsize::new(0);
            let mut real = REAL.load(Relaxed);
            if real == 0 {
                real = dlsym(-1isize as *mut c_void, c"preadv64v2".as_ptr()) as usize;
                REAL.store(real, Relaxed);
            }
            let real: unsafe extern "C" fn(c_int, *const Part, c_int, i64, c_int) -> isize = std::mem::transmute(real);
            loop {
                let faults = ready(|touch| {
                    touch(v.cast(), n as usize * std::mem::size_of::<Part>());
                    parts(v, n, touch);
                });
                let count = parts(v, n, &|_, _| ());
                let mut first = if n > 0 { *v } else { Part { base: null(), len: 0 } };
                let (iov, count) = if n > 0 && some(first.len) < first.len {
                    first.len = some(first.len);
                    (&first as *const Part, 1)
                } else { (v, count) };
                if FAULTS.load(Relaxed) == faults { return real(fd, iov, count, at, flags); }
            }
        }
        calls! {
            fn read(fd: c_int, b: B, n: usize) -> isize { |t| t(b, some(n)); fd, b, some(n) }
            fn write(fd: c_int, b: B, n: usize) -> isize { |t| t(b, some(n)); fd, b, some(n) }
            fn pread64(fd: c_int, b: B, n: usize, at: i64) -> isize { |t| t(b, some(n)); fd, b, some(n), at }
            fn pwrite64(fd: c_int, b: B, n: usize, at: i64) -> isize { |t| t(b, some(n)); fd, b, some(n), at }
            fn recv(fd: c_int, b: B, n: usize, flags: c_int) -> isize { |t| t(b, some(n)); fd, b, some(n), flags }
            fn send(fd: c_int, b: B, n: usize, flags: c_int) -> isize { |t| t(b, some(n)); fd, b, some(n), flags }
            fn recvfrom(fd: c_int, b: B, n: usize, flags: c_int, a: B, l: B) -> isize { |t| { t(b, some(n)); name(t, a, l) }; fd, b, some(n), flags, a, l }
            fn sendto(fd: c_int, b: B, n: usize, flags: c_int, a: B, l: u32) -> isize { |t| { t(b, some(n)); t(a, l as usize) }; fd, b, some(n), flags, a, l }
            fn recvmsg(fd: c_int, m: *const Msg, flags: c_int) -> isize { |t| msg(t, m); fd, m, flags }
            fn sendmsg(fd: c_int, m: *const Msg, flags: c_int) -> isize { |t| msg(t, m); fd, m, flags }
            fn readv(fd: c_int, v: *const Part, n: c_int) -> isize { |t| { t(v.cast(), n as usize * 16); parts(v, n, t); }; fd, if n > 0 && some((*v).len) < (*v).len { &Part { base: (*v).base, len: some((*v).len) } } else { v }, parts(v, n, &|_, _| ()) }
            fn writev(fd: c_int, v: *const Part, n: c_int) -> isize { |t| { t(v.cast(), n as usize * 16); parts(v, n, t); }; fd, if n > 0 && some((*v).len) < (*v).len { &Part { base: (*v).base, len: some((*v).len) } } else { v }, parts(v, n, &|_, _| ()) }
            fn open64(p: C, flags: c_int, mode: c_int) -> c_int { |t| text(t, p); p, flags, mode }
            fn opendir(p: C) -> B { |t| text(t, p); p }
            fn stat64(p: C, b: B) -> c_int { |t| { text(t, p); t(b, 144) }; p, b }
            fn lstat64(p: C, b: B) -> c_int { |t| { text(t, p); t(b, 144) }; p, b }
            fn statx(fd: c_int, p: C, flags: c_int, mask: u32, b: B) -> c_int { |t| { text(t, p); t(b, 256) }; fd, p, flags, mask, b }
            fn access(p: C, mode: c_int) -> c_int { |t| text(t, p); p, mode }
            fn mkdir(p: C, mode: c_int) -> c_int { |t| text(t, p); p, mode }
            fn rmdir(p: C) -> c_int { |t| text(t, p); p }
            fn chdir(p: C) -> c_int { |t| text(t, p); p }
            fn chmod(p: C, mode: c_int) -> c_int { |t| text(t, p); p, mode }
            fn chown(p: C, user: c_int, group: c_int) -> c_int { |t| text(t, p); p, user, group }
            fn utime(p: C, b: B) -> c_int { |t| { text(t, p); t(b, 16) }; p, b }
            fn rename(p: C, to: C) -> c_int { |t| { text(t, p); text(t, to) }; p, to }
            fn symlink(p: C, to: C) -> c_int { |t| { text(t, p); text(t, to) }; p, to }
            fn linkat(d: c_int, p: C, e: c_int, to: C, flags: c_int) -> c_int { |t| { text(t, p); text(t, to) }; d, p, e, to, flags }
            fn readlink(p: C, b: B, n: usize) -> isize { |t| { text(t, p); t(b, some(n)) }; p, b, some(n) }
            fn realpath(p: C, b: B) -> B { |t| { text(t, p); t(b, 4096) }; p, b }
            fn getcwd(b: B, n: usize) -> B { |t| t(b, some(n)); b, some(n) }
            fn connect(fd: c_int, a: B, l: u32) -> c_int { |t| t(a, l as usize); fd, a, l }
            fn bind(fd: c_int, a: B, l: u32) -> c_int { |t| t(a, l as usize); fd, a, l }
            fn accept4(fd: c_int, a: B, l: B, flags: c_int) -> c_int { |t| name(t, a, l); fd, a, l, flags }
            fn waitpid(pid: c_int, b: B, flags: c_int) -> c_int { |t| t(b, 4); pid, b, flags }
            fn unlink(p: C) -> c_int { |t| text(t, p); p }
            fn poll(v: B, n: usize, ms: c_int) -> c_int { |t| t(v, n * 8); v, n, ms }
            fn getsockopt(fd: c_int, level: c_int, name: c_int, b: B, l: *const u32) -> c_int { |t| { t(l.cast(), 4); t(b, *l as usize) }; fd, level, name, b, l }
            fn setsockopt(fd: c_int, level: c_int, name: c_int, b: B, l: u32) -> c_int { |t| t(b, l as usize); fd, level, name, b, l }
            fn getrandom(b: B, n: usize, flags: u32) -> isize { |t| t(b, some(n)); b, some(n), flags }
            fn execvp(file: *const c_char, args: *const *const c_char) -> c_int { |t| { text(t, file); texts(t, args) }; file, args }
            fn posix_spawnp(pid: B, file: *const c_char, actions: B, attr: B, args: *const *const c_char, env: *const *const c_char) -> c_int
                { held |t| { text(t, file); texts(t, args); texts(t, env) }; pid, file, actions, session(attr), args, env }
        }

        // ---- the blocks. As in `pages`, but what is known of a page is not in it, so it can be far.

        /// The blocks of more than 1024 bytes in a page: how many there are of each size.
        const ALL: [usize; 22] = [112, 96, 80, 64, 56, 48, 40, 32, 28, 24, 20, 16, 14, 12, 10, 8, 7, 6, 5, 4, 3, 2];
        const BIG: usize = { let mut i = 0; while PAGE / ALL[i] < 1100 { i += 1; } 22 - i };
        const SIZES: [usize; BIG] = { let (mut s, mut i) = ([0; BIG], 0); while i < BIG { s[i] = PAGE / ALL[22 - BIG + i] & !15; i += 1; } s };
        /// The small sizes: in steps of 16 up to 256, 32 up to 512 and 64 up to 1024. Each size has a page
        /// that is not full, and these are big.
        const SMALL: usize = 33;
        const STEPS: [u8; 65] = { let (mut t, mut i) = ([1; 65], 1); while i <= 64 { t[i] = if i <= 16 { i } else if i <= 32 { 16 + (i - 15) / 2 } else { 24 + (i - 29) / 4 } as u8; i += 1; } t };
        const CLASSES: usize = SMALL + SIZES.len();
        /// The class of what needs whole pages, and the sizes for that: 4 for each power of two.
        const WHOLE: u16 = 255;
        const SPANS: usize = 80;
        /// Up to so many whole pages, those that are free and still there are used again as they are:
        /// a list or a buffer made and dropped in each turn does not ask the system for memory.
        const AGAIN: usize = 16;

        // The first two fields are known to kx_tuple.
        #[repr(C)]
        struct Info {
            free: *mut u8,
            used: u32,
            class: u16,
            full: bool,
            /// The part that never had blocks, up to `end`. Of whole pages, `end` is the size.
            rest: usize,
            end: usize,
            next: *mut Info,
            prev: *mut Info,
        }

        pub struct Pools {
            base: usize,
            info: *mut Info,
            current: [*mut Info; CLASSES],
            partial: [*mut Info; CLASSES],
            /// Places without a page.
            empty: *mut Info,
            /// The places never used are between these.
            fresh: usize,
            top: usize,
            spans: [*mut Info; SPANS],
            /// How many pages have blocks, in memory or not.
            pages: usize,
        }

        struct Sentinel(UnsafeCell<Info>);
        // SAFETY: only the thread of the VM uses it.
        unsafe impl Sync for Sentinel {}
        static NO_PAGE: Sentinel = Sentinel(UnsafeCell::new(Info { free: null_mut(), used: 1, class: 0, full: false, rest: 0, end: 0, next: null_mut(), prev: null_mut() }));
        static POOLS: Global<Pools> = Global(UnsafeCell::new(Pools {
            base: 0, info: null_mut(), current: [NO_PAGE.0.get(); CLASSES], partial: [null_mut(); CLASSES], empty: null_mut(), fresh: 0, top: HEAP,
            spans: [null_mut(); SPANS], pages: 0,
        }));

        const _: () = { let mut i = 1; while i <= 64 { let c = STEPS[i] as usize; assert!(class_size(c) >= i * 16 && class_size(c - 1) < i * 16); i += 1; } };
        fn class(size: usize) -> usize { if size <= 1024 { STEPS[size / 16] as usize } else { SMALL + SIZES.partition_point(|s| *s < size) } }
        const fn class_size(c: usize) -> usize { match c { 0..=16 => c * 16, 17..=24 => (c - 8) * 32, 25..SMALL => (c - 16) * 64, _ => SIZES[c - SMALL] } }
        /// The class of a number of pages, and how many it has.
        fn span(n: usize) -> (usize, usize) {
            if n <= 8 { return (n, n); }
            let shift = n.ilog2() as usize - 2;
            let quarters = (n - 1 >> shift) + 1;
            (shift * 4 + quarters, quarters << shift)
        }

        /// Where the page is from which blocks of a size are taken now.
        pub fn current(size: usize) -> usize { unsafe { &raw const (*Pools::the()).current[class(size)] as usize } }

        impl Pools {
            #[inline(always)]
            pub fn the() -> *mut Self { POOLS.0.get() }
            unsafe fn number(&self, i: *mut Info) -> usize { i.offset_from(self.info) as usize }

            #[inline(always)]
            unsafe fn take(&mut self, c: usize) -> *mut u8 {
                let page = self.current[c];
                let block = (*page).free;
                if block.is_null() { return self.refill(c); }
                (*page).free = *(block as *mut *mut u8);
                (*page).used += 1;
                block
            }

            #[cold]
            #[inline(never)]
            unsafe fn refill(&mut self, c: usize) -> *mut u8 {
                loop {
                    let page = self.current[c];
                    if !(*page).free.is_null() { return self.take(c); }
                    let size = class_size(c);
                    if (*page).rest < (*page).end {
                        let end = ((*page).rest + size.max(4096 / size * size)).min((*page).end);
                        let mut at = end;
                        while at > (*page).rest {
                            at -= size;
                            *(at as *mut *mut u8) = (*page).free;
                            (*page).free = at as *mut u8;
                        }
                        (*page).rest = end;
                        return self.take(c);
                    }
                    (*page).full = true;
                    // Better one that is not compressed, if it is easy to find.
                    let mut next = self.partial[c];
                    let mut other = next;
                    for _ in 0..8 {
                        if other.is_null() { break; }
                        if kind((*PAGER.0.get()).entry(self.number(other) as u32)) == ACTIVE { next = other; break; }
                        other = (*other).next;
                    }
                    if next.is_null() { next = self.page(c); } else { self.unlink(next); }
                    if next.is_null() { return null_mut(); }
                    self.current[c] = next;
                }
            }

            unsafe fn page(&mut self, c: usize) -> *mut Info {
                let page = if !self.empty.is_null() { let p = self.empty; self.empty = (*p).next; p }
                    else if self.fresh < self.top { self.fresh += 1; self.info.add(self.fresh - 1) }
                    else { return null_mut() };
                let place = self.number(page);
                self.pages += 1;
                locked(|p| p.bring(place as u32, true));
                let (start, size) = (self.base + place * PAGE, class_size(c));
                page.write(Info { free: null_mut(), used: 0, class: c as u16, full: false, rest: start, end: start + PAGE / size * size, next: null_mut(), prev: null_mut() });
                page
            }

            unsafe fn unlink(&mut self, page: *mut Info) {
                let (next, prev) = ((*page).next, (*page).prev);
                if prev.is_null() { self.partial[(*page).class as usize] = next; } else { (*prev).next = next; }
                if !next.is_null() { (*next).prev = prev; }
            }

            #[cold]
            #[inline(never)]
            unsafe fn changed(&mut self, page: *mut Info) {
                let c = (*page).class as usize;
                if (*page).full {
                    (*page).full = false;
                    let first = self.partial[c];
                    (*page).prev = null_mut();
                    (*page).next = first;
                    if !first.is_null() { (*first).prev = page; }
                    self.partial[c] = page;
                }
                if (*page).used == 0 && page != self.current[c] {
                    self.unlink(page);
                    (*page).next = self.empty;
                    self.empty = page;
                    self.pages -= 1;
                    let place = self.number(page) as u32;
                    locked(|p| p.release(place, true));
                }
            }

            /// Whole pages. They get their memory when they are used.
            #[cold]
            unsafe fn whole(&mut self, size: usize) -> *mut u8 {
                let (class, pages) = span(size.div_ceil(PAGE));
                if class >= SPANS { return null_mut(); }
                let mut first = self.spans[class];
                if !first.is_null() {
                    self.spans[class] = (*first).next;
                    let (place, n) = (self.number(first) as u32, size.div_ceil(PAGE) as u32);
                    if n as usize <= AGAIN { locked(|p| for i in place..place + n { if kind(p.entry(i)) == KEPT { p.bring(i, true); } }); }
                } else {
                    if self.top - self.fresh < pages { return null_mut(); }
                    self.top -= pages;
                    first = self.info.add(self.top);
                }
                (*first).class = WHOLE;
                (*first).end = size;
                self.pages += size.div_ceil(PAGE);
                (self.base + self.number(first) * PAGE) as *mut u8
            }

            #[cold]
            unsafe fn free_whole(&mut self, first: *mut Info) {
                let ((class, _), place, n) = (span((*first).end.div_ceil(PAGE)), self.number(first) as u32, (*first).end.div_ceil(PAGE));
                locked(|p| {
                    let keep = n <= AGAIN;
                    for i in 0..n as u32 { if p.entry(place + i) != NONE { p.release(place + i, keep); } }
                    if !keep { p.hide(place, n); }
                });
                (*first).next = self.spans[class];
                self.spans[class] = first;
                self.pages -= n;
            }
        }

        impl Pools {
            pub unsafe fn start(&mut self, region: usize, size: Size) {
                self.base = region;
                // At the end of the region, so what is known of old pages can be compressed too.
                self.info = (region + REGION - HEAP * std::mem::size_of::<Info>()) as *mut Info;
                (*PAGER.0.get()).start(region, size);
            }

            /// Called once a second.
            pub unsafe fn tick(&mut self) {
                // The memory of files, as the pages are, is in the third number too.
                let used = std::fs::read_to_string("/proc/self/statm").ok().and_then(|s| {
                    let mut n = s.split(' ').map(|n| n.parse::<usize>().unwrap_or(0));
                    Some(n.nth(1)?.saturating_sub(n.next()?) * 4096)
                });
                if let Some((ms, faults, target)) = locked(|p| { p.fit(used.unwrap_or(p.others)); p.second() }) {
                    let mb = target as f64 / (1 << 20) as f64;
                    eprintln!("kylix: warning: spending {ms} ms/s swapping pages ({faults} faults/s) with target {mb:.0} MB; increase KYLIX_TARGET or --target");
                }
            }

            /// A block with this size, a multiple of 16, aligned to 16. Null if there is none.
            #[inline(always)]
            pub unsafe fn alloc(&mut self, size: usize) -> *mut u8 {
                if size <= 1024 { self.take(STEPS[size / 16] as usize) } else if size <= PAGE / 2 { self.take(class(size)) } else { self.whole(size) }
            }

            #[inline(always)]
            pub unsafe fn free(&mut self, block: *mut u8) {
                let page = self.info.add((block as usize - self.base) / PAGE);
                if (*page).class == WHOLE { return self.free_whole(page); }
                (*page).used -= 1;
                // The last block of a page that goes away: it may be compressed or in the file, and does not have to come back.
                if (*page).used > 0 || page == self.current[(*page).class as usize] {
                    *(block as *mut *mut u8) = (*page).free;
                    (*page).free = block;
                }
                if (*page).used == 0 || (*page).full { self.changed(page); }
            }

            /// Whether a block is good for another size too, and then it has that one.
            pub unsafe fn fits(&self, block: *mut u8, size: usize) -> bool {
                let page = self.info.add((block as usize - self.base) / PAGE);
                if (*page).class == WHOLE {
                    let fits = size > PAGE / 2 && size.div_ceil(PAGE) == (*page).end.div_ceil(PAGE);
                    if fits { (*page).end = size; }
                    fits
                }
                else { size <= PAGE / 2 && class(size) == (*page).class as usize }
            }

            /// Whether its page may become empty sooner if the content of this block moves to a new one.
            pub unsafe fn sparse(&self, block: *mut u8) -> bool {
                let page = self.info.add((block as usize - self.base) / PAGE);
                let c = (*page).class as usize;
                c != WHOLE as usize && page != self.current[c] && (*page).used as usize * class_size(c) < PAGE / 2
                    && kind((*PAGER.0.get()).entry(self.number(page) as u32)) == ACTIVE
            }
        }

        pub fn present(at: usize) -> bool {
            let place = at.wrapping_sub(REGION_AT.load(Relaxed)) / PAGE;
            // SAFETY: only the number of the place is read.
            place >= PLACES || unsafe { kind((*PAGER.0.get()).entry(place as u32)) == ACTIVE }
        }

        /// Addresses for the table of lists, whose pages come from the pools too.
        pub fn table() -> *mut u8 { (REGION_AT.load(Relaxed) + (HEAP + STACK) * PAGE) as *mut u8 }

        /// Run the VM with its stack in the pools too. The stack of its thread stays
        /// for the faults: a child process and the library of threads use that one.
        pub fn with_stack(run: extern "C" fn()) {
            let top = REGION_AT.load(Relaxed) + (HEAP + STACK) * PAGE - 64;
            // SAFETY: nobody else uses that part of the region. `run` returns, or ends the process.
            unsafe {
                #[cfg(target_arch = "x86_64")]
                std::arch::asm!("mov r12, rsp", "mov rsp, {top}", "call {run}", "mov rsp, r12", top = in(reg) top, run = in(reg) run, out("r12") _, clobber_abi("C"));
                #[cfg(target_arch = "aarch64")]
                std::arch::asm!("mov x20, sp", "mov sp, {top}", "blr {run}", "mov sp, x20", top = in(reg) top, run = in(reg) run, out("x20") _, clobber_abi("C"));
                #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
                compile_error!("how to change the stack in this processor?");
            }
        }

        /// The size of the block of an address.
        pub unsafe fn size_of(block: *mut u8) -> usize {
            let p = &*POOLS.0.get();
            let page = p.info.add((block as usize - p.base) / PAGE);
            if (*page).class == WHOLE { (*page).end } else { class_size((*page).class as usize) }
        }

        /// The bytes of the pages with blocks, also of those that are compressed or in the file.
        pub fn taken() -> usize { unsafe { (*Pools::the()).pages * PAGE } }

        /// What happened, for KYLIX_POOLS_REPORT.
        pub fn report() {
            // SAFETY: with the lock.
            unsafe {
                let (s, active, free, blocks, spare, end, ring, most, grown) = locked(|p| (p.seen, p.active - p.lost, p.free_len, p.blocks, p.spare_len, p.disk.end, p.disk.ring >= 0, p.most * PAGE + p.most_blocks * BLOCK, p.grown));
                let mb = |n: usize| n as f64 / (1 << 20) as f64;
                eprintln!("pools: {:.1} of {:.1} MB, after growing {grown} times", mb(active * PAGE + blocks * BLOCK), mb(most));
                eprintln!("pools: active {:.1} MB ({:.1} free), compressed {:.1} MB ({:.1} free), file {:.0} MB{}", mb(active * PAGE), mb(free * PAGE),
                    mb(blocks * BLOCK), mb(spare * BLOCK), mb(end as usize * PART), if ring { " with io_uring" } else { "" });
                eprintln!("pools: {} pages compressed to {:.0}%, {} uncompressed, {} written ({} for being old), {} read, {} moved in the file, {} watched and used", s.packed,
                    s.bytes as f64 * 100.0 / (s.packed.max(1) * PAGE as u64) as f64, s.unpacked, s.written, s.direct, s.read, s.moved, s.touched);
                eprintln!("pools: {} pages needed, {:.0} us each, the longest {:.0} us", s.pauses, s.total as f64 / 1e3 / s.pauses.max(1) as f64, s.longest as f64 / 1e3);
            }
        }
    }
    pub use pools::{report, table, taken, turn, with_stack, TABLE};

    /// For a C library that lets the program choose where its memory comes from.
    pub fn for_library() -> [*const (); 3] {
        type P = *mut u8;
        const ANY: Layout = Layout::new::<u128>();
        // SAFETY: as malloc, realloc and free. The size of a block of the region is known by its page.
        unsafe extern "C" fn get(size: usize, _: *const u8, _: i32) -> P { if size == 0 { null_mut() } else { Memory.alloc(Layout::from_size_align_unchecked(size, 16)) } }
        unsafe extern "C" fn change(old: P, size: usize, file: *const u8, line: i32) -> P {
            if old.is_null() { return get(size, file, line); }
            if size == 0 { free_it(old, file, line); return null_mut(); }
            if !ours(old) { return System.realloc(old, ANY, size); }
            let had = pools::size_of(old);
            if size <= had && size > had / 2 { return old; }
            let new = get(size, file, line);
            if !new.is_null() { std::ptr::copy_nonoverlapping(old, new, had.min(size)); free_it(old, file, line); }
            new
        }
        unsafe extern "C" fn free_it(old: P, _: *const u8, _: i32) { if !old.is_null() { Memory.dealloc(old, ANY) } }
        [get as *const (), change as *const (), free_it as *const ()]
    }
}

#[global_allocator]
static MEMORY: memory::Memory = memory::Memory;

// ============================================================================
// Lists: pieces of up to 256 bytes, found by a table
// ============================================================================

/// A list is a chain of pieces, each one with its count of references in a row of a table. A value
/// says the row and how many elements of the piece are left, so `tl` is a subtraction. Only the row
/// knows where the elements are: the VM can move them to give a piece the size it needs.
/// The elements go from the last to the first: one more at the front goes to the next free place.
mod list {
    use super::{kind, Raw, Term};
    use std::alloc::{alloc, dealloc, Layout};
    use std::marker::PhantomData;
    use std::mem::{forget, ManuallyDrop};

    /// What a `Term::Cons` holds: the piece and its elements that are part of this list, one at least.
    /// In one number, `left` above `row`, for the processor to move it at once.
    #[repr(transparent)]
    pub struct List(u64);

    /// Without a block (`cap` 0), `data` is the only element, or up to 8 bytes of text, and the tail is
    /// []. A block starts with the tail, and has `cap` words. A row in no use has the next one in `data`.
    #[derive(Clone, Copy)]
    #[repr(C)]
    pub struct Row {
        count: u32,
        len: u8,
        cap: u8,
        /// Whether all are integers from 0 to 255, with a byte each. Otherwise they have a word.
        text: bool,
        /// When the block got its size, in the time of `CLOCK`.
        time: u8,
        data: u64,
    }

    const PAGE_ROWS: u32 = 4096 / std::mem::size_of::<Row>() as u32;
    /// The words of the biggest block: 256 bytes.
    const FULL: usize = 32;
    /// The rows that can exist. The system only gives memory to those in use.
    const ROWS: usize = 1 << 32;

    pub static mut TABLE: *mut Row = std::ptr::null_mut();
    /// Rows never used start here.
    static mut TOP: u32 = 0;
    /// New rows come from one page until it is full, to touch few pages: these are its free rows. The
    /// other pages keep theirs in their first row, that is not for a list: in `data` it has the first
    /// free one and, above, the next page with some. The page with the last one freed is the first.
    static mut FREE: u32 = 0;
    static mut CURRENT: u32 = 0;
    static mut PARTIAL: u32 = NO_PAGE;
    const NO_PAGE: u32 = 1;
    /// Changes each time a process gets its turn.
    static mut CLOCK: u8 = 0;
    /// Where `cool` goes on.
    static mut NEXT: u32 = 1;

    // ---- words: a term in 8 bytes, with its kind in the first 4 bits

    const VALUE: u64 = (1 << 60) - 1;
    const NIL: u64 = (kind::NIL as u64) << 60;
    /// What does not fit in 60 bits goes to a block of its own.
    const BOXED: u8 = kind::FLOAT;

    #[inline(always)]
    fn tag(w: u64) -> u8 { (w >> 60) as u8 }
    /// Whether the word counts as a reference to something.
    #[inline(always)]
    fn owns(w: u64) -> bool { tag(w) >= kind::CONS || tag(w) == BOXED }

    fn word(t: Term) -> u64 { word_of(t.into_raw()) }

    /// The word for a term, and the owner of what the term refers to.
    #[inline(always)]
    fn word_of([a, b]: Raw) -> u64 {
        match a as u8 {
            kind::INT if (b as i64) << 4 >> 4 == b as i64 => b & VALUE,
            kind::ATOM => (kind::ATOM as u64) << 60 | a >> 32,
            kind::NIL => NIL,
            // A list or a pointer.
            tag @ (kind::CONS..) => (tag as u64) << 60 | b,
            tag @ (kind::PID | kind::PORT | kind::REF) if b <= VALUE => (tag as u64) << 60 | b,
            // SAFETY: the term was given to this function.
            _ => (BOXED as u64) << 60 | Box::into_raw(Box::new(unsafe { Term::from_raw([a, b]) })) as u64,
        }
    }

    /// The term of a word, which still is the owner of what it refers to.
    #[inline(always)]
    unsafe fn raw(w: u64) -> Raw {
        match tag(w) {
            kind::INT => [kind::INT as u64, ((w << 4) as i64 >> 4) as u64],
            kind::ATOM => [kind::ATOM as u64 | w << 32, 0],
            BOXED => *((w & VALUE) as *const Raw),
            tag => [tag as u64, w & VALUE],
        }
    }
    #[inline(always)]
    unsafe fn term(w: u64) -> ManuallyDrop<Term> { ManuallyDrop::new(Term::from_raw(raw(w))) }

    /// The term of a word that ends here.
    #[inline(always)]
    unsafe fn take(w: u64) -> Raw {
        let t = raw(w);
        if tag(w) == BOXED { drop(Box::from_raw((w & VALUE) as *mut Raw)); }
        t
    }
    #[inline(always)]
    unsafe fn free(w: u64) { if owns(w) { Term::from_raw(take(w)).end(); } }
    #[inline(always)]
    unsafe fn copy(w: u64) -> Raw { let t = raw(w); if owns(w) { Term::retain(&t); } t }
    #[inline(always)]
    unsafe fn copy_word(w: u64) -> u64 { if owns(w) { word_of(copy(w)) } else { w } }

    // ---- rows

    fn layout(cap: usize) -> Layout { Layout::from_size_align(cap * 8, 8).unwrap() }
    unsafe fn block(cap: usize) -> *mut u64 {
        let p = alloc(layout(cap)) as *mut u64;
        if p.is_null() { std::alloc::handle_alloc_error(layout(cap)) }
        p
    }

    /// The words of a block for `n` elements: the allocator gives them in pairs.
    fn needs(n: usize, text: bool) -> usize { ((if text { n.div_ceil(8) } else { n }) + 2) & !1 }

    #[inline(always)]
    unsafe fn at(row: u32) -> *mut Row { TABLE.add(row as usize) }

    impl Row {
        /// The elements that fit.
        #[inline(always)]
        fn room(&self) -> usize { (self.cap as usize).max(2) - 1 << if self.text { 3 } else { 0 } }
        #[inline(always)]
        unsafe fn slots(&mut self) -> *mut u64 { if self.cap == 0 { &mut self.data } else { (self.data as *mut u64).add(1) } }
        #[inline(always)]
        unsafe fn tail(&self) -> u64 { if self.cap == 0 { NIL } else { *(self.data as *const u64) } }
        #[inline(always)]
        unsafe fn get(&mut self, i: usize) -> u64 { let p = self.slots(); if self.text { *(p as *const u8).add(i) as u64 } else { *p.add(i) } }
        #[inline(always)]
        unsafe fn set(&mut self, i: usize, w: u64) { let p = self.slots(); if self.text { *(p as *mut u8).add(i) = w as u8; } else { *p.add(i) = w; } }
        /// Whether it got its size a moment ago: a list that grows fast goes on growing.
        unsafe fn recent(&self) -> bool { CLOCK.wrapping_sub(self.time) <= 1 }

        /// Forget the elements that no list has any more. Only for the last owner.
        #[inline(always)]
        unsafe fn trim(&mut self, left: u32) { if self.len as u32 != left { self.cut(left) } }
        #[cold]
        unsafe fn cut(&mut self, left: u32) {
            while self.len as u32 > left {
                self.len -= 1;
                free(self.get(self.len as usize));
            }
        }

        /// Move to a block of this size.
        unsafe fn resize(&mut self, cap: usize, text: bool) {
            let (to, from, n) = (block(cap), self.slots(), self.len as usize);
            *to = self.tail();
            if text != self.text {
                for i in 0..n { *to.add(1 + i) = self.get(i); }
            } else {
                std::ptr::copy_nonoverlapping(from as *const u8, to.add(1) as *mut u8, if text { n } else { n * 8 });
            }
            if self.cap > 0 { dealloc(self.data as *mut u8, layout(self.cap as usize)); }
            (self.data, self.cap, self.text, self.time) = (to as u64, cap as u8, text, CLOCK);
        }
    }

    #[inline(always)]
    unsafe fn new_row(r: Row) -> u32 {
        if FREE == 0 { other_page(); }
        let row = FREE;
        FREE = (*at(row)).data as u32;
        *at(row) = r;
        row
    }

    /// Rows for new lists from the next page with free ones, or from a new page.
    #[cold]
    #[inline(never)]
    unsafe fn other_page() {
        if PARTIAL != NO_PAGE {
            CURRENT = PARTIAL;
            let first = &mut *at(CURRENT);
            (FREE, PARTIAL) = (first.data as u32, (first.data >> 32) as u32);
            first.data = 0;
            return;
        }
        if TOP as usize + PAGE_ROWS as usize >= ROWS { eprintln!("too many lists"); std::process::abort(); }
        CURRENT = TOP;
        TOP += PAGE_ROWS;
        for row in CURRENT..TOP { *at(row) = Row { count: 0, len: 0, cap: 0, text: false, time: 0, data: if row + 1 < TOP && row > CURRENT { row as u64 + 1 } else { 0 } }; }
        FREE = CURRENT + 1;
    }

    #[inline(always)]
    unsafe fn free_row(row: u32) {
        let page = row & !(PAGE_ROWS - 1);
        let x = &mut *at(row);
        x.count = 0;
        if page == CURRENT { x.data = FREE as u64; FREE = row; return; }
        let first = &mut *at(page);
        x.data = first.data as u32 as u64;
        if first.data as u32 == 0 { first.data = (PARTIAL as u64) << 32; PARTIAL = page; }
        first.data = first.data & !0xffff_ffff | row as u64;
    }

    /// A piece with one element. `cap` is the size of its block if it needs one.
    #[inline]
    unsafe fn first(w: u64, tail: u64, cap: usize) -> List {
        let (mut r, text) = (Row { count: 1, len: 1, cap: 0, text: w < 256, time: CLOCK, data: w }, w < 256);
        if tail != NIL {
            let p = block(cap);
            *p = tail;
            if text { *(p.add(1) as *mut u8) = w as u8; } else { *p.add(1) = w; }
            (r.cap, r.data) = (cap as u8, p as u64);
        }
        List::new(new_row(r), 1)
    }

    #[inline(always)]
    pub fn cons(h: Raw, t: Raw) -> List {
        let w = word_of(h);
        // SAFETY: the list was given to this function, and so is its reference to the row.
        unsafe {
            if t[0] as u8 != kind::CONS { return first(w, word_of(t), 2); }
            let l = List(t[1]);
            let x = &mut *at(l.row());
            if x.count == 1 { x.trim(l.left()); }
            // Others may have this piece too. They do not see what is after their elements, but would
            // keep it alive: only what owns nothing goes there.
            else if x.len as u32 != l.left() || owns(w) { return first(w, l.word(), 2); }
            if (!x.text || w < 256) && (l.left() as usize) < x.room() {
                x.set(l.left() as usize, w);
                x.len += 1;
                let up = List::new(l.row(), l.left() + 1);
                forget(l);
                return up;
            }
            grow(w, l)
        }
    }

    pub fn table() -> usize { unsafe { TABLE as usize } }
    /// The same with words, as the machine code has them: `t` is of a list or [].
    pub unsafe fn cons_words(h: u64, t: u64) -> List { cons(raw(h), raw(t)) }

    /// Put an element in a piece without room for it.
    #[inline(never)]
    unsafe fn grow(w: u64, l: List) -> List {
        let x = &mut *at(l.row());
        let (n, text, fast) = (l.left() as usize, x.text && w < 256, x.recent());
        let cap = needs(n + 1, text);
        if cap > FULL || x.text && !text && n > 7 {
            return first(w, l.word(), if fast && cap > FULL { FULL } else { 2 });
        }
        x.resize(if !fast { cap } else if cap <= 8 { 8 } else { FULL }, text);
        x.set(n, w);
        x.len += 1;
        let up = List::new(l.row(), l.left() + 1);
        forget(l);
        up
    }

    impl Clone for List {
        #[inline(always)]
        fn clone(&self) -> Self {
            // SAFETY: the row of a list that exists.
            unsafe { let x = at(self.row()); (*x).count = (*x).count.checked_add(1).expect("too many references to a list"); }
            List::new(self.row(), self.left())
        }
    }

    impl Drop for List {
        #[inline(always)]
        fn drop(&mut self) {
            // SAFETY: as above. This one does not use the row any more.
            unsafe { let x = at(self.row()); if (*x).count > 1 { (*x).count -= 1; } else { bury(self.row()); } }
        }
    }

    /// What is left of long lists that nobody refers to: freeing them is work for more than one turn.
    static mut LATER: Vec<u32> = vec![];

    #[inline(always)]
    pub fn sweep() { unsafe { if !(*(&raw const LATER)).is_empty() { sweep_some(); } } }
    pub fn swept() -> bool { unsafe { (*(&raw const LATER)).is_empty() } }

    #[cold]
    fn sweep_some() {
        let start = super::Instant::now();
        // SAFETY: as in `bury`, that puts back what is left each time.
        unsafe {
            while let Some(row) = (*(&raw mut LATER)).pop() {
                bury(row);
                if start.elapsed() > super::Duration::from_millis(1) { break; }
            }
        }
    }

    /// Free a piece and those after it, in a loop: a list can have millions.
    #[inline(never)]
    unsafe fn bury(mut row: u32) {
        let mut left = 1000;
        loop {
            left -= 1;
            if left == 0 { (*(&raw mut LATER)).push(row); return; }
            let mut x = *at(row);
            free_row(row);
            let tail = x.tail();
            if !x.text { for i in 0..x.len as usize { free(x.get(i)); } }
            if x.cap > 0 { dealloc(x.data as *mut u8, layout(x.cap as usize)); }
            if tag(tail) != kind::CONS { return free(tail); }
            row = tail as u32;
            let next = at(row);
            if (*next).count > 1 { (*next).count -= 1; return; }
        }
    }

    impl std::fmt::Debug for List {
        fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.debug_list().entries(Cells::of(self).map(|x| (*x).clone())).finish() }
    }

    /// A term read from a list, without a reference of its own.
    pub struct Peek<'a>(ManuallyDrop<Term>, PhantomData<&'a Term>);
    impl std::ops::Deref for Peek<'_> {
        type Target = Term;
        #[inline(always)]
        fn deref(&self) -> &Term { &self.0 }
    }

    impl List {
        #[inline(always)]
        fn new(row: u32, left: u32) -> Self { List((left as u64) << 32 | row as u64) }
        #[inline(always)]
        fn row(&self) -> u32 { self.0 as u32 }
        #[inline(always)]
        fn left(&self) -> u32 { (self.0 >> 32) as u32 }
        #[inline(always)]
        fn word(self) -> u64 { let w = (kind::CONS as u64) << 60 | self.0; forget(self); w }
        #[inline(always)]
        pub fn raw(self) -> Raw { let b = self.0; forget(self); [kind::CONS as u64, b] }
        #[inline(always)]
        unsafe fn head_word(&self) -> u64 { (*at(self.row())).get(self.left() as usize - 1) }
        /// The tail, as part of this list.
        #[inline(always)]
        unsafe fn rest(&self) -> u64 {
            if self.left() > 1 { (kind::CONS as u64) << 60 | (self.0 - (1 << 32)) } else { (*at(self.row())).tail() }
        }

        // SAFETY of these: the list keeps its row, and `Peek` does not outlive the list.
        #[inline(always)]
        pub fn head(&self) -> Term { unsafe { Term::from_raw(copy(self.head_word())) } }
        #[inline(always)]
        pub fn tail(&self) -> Term { unsafe { Term::from_raw(copy(self.rest())) } }
        #[inline(always)]
        pub fn split(&self) -> (Raw, Raw) { unsafe { (copy(self.head_word()), copy(self.rest())) } }
        #[inline(always)]
        pub fn peek(&self) -> (Peek<'_>, Peek<'_>) { unsafe { (Peek(term(self.head_word()), PhantomData), Peek(term(self.rest()), PhantomData)) } }
        /// The lists and pieces that use this piece.
        pub fn owners(&self) -> usize { unsafe { (*at(self.row())).count as usize } }
        /// Whether both are the same elements in the same place.
        pub fn is(&self, other: &List) -> bool { self.row() == other.row() && self.left() == other.left() }

        /// The head and the tail. The last owner takes them without counting.
        #[inline(always)]
        pub fn pop(self) -> (Raw, Raw) {
            // SAFETY: the reference of this list goes to the tail, or ends here.
            unsafe {
                let x = &mut *at(self.row());
                let (row, left) = (self.row(), self.left() - 1);
                if x.count > 1 {
                    let h = copy(x.get(left as usize));
                    if left > 0 { forget(self); return (h, List::new(row, left).raw()); }
                    return (h, copy(x.tail()));
                }
                x.trim(left + 1);
                let h = take(x.get(left as usize));
                x.len -= 1;
                forget(self);
                if left > 0 { return (h, List::new(row, left).raw()); }
                let tail = take(x.tail());
                if x.cap > 0 { dealloc(x.data as *mut u8, layout(x.cap as usize)); }
                free_row(row);
                (h, tail)
            }
        }
        pub fn take(self) -> (Term, Term) { let (h, t) = self.pop(); unsafe { (Term::from_raw(h), Term::from_raw(t)) } }
    }

    /// Goes through the elements of a list. `rest` is what follows, in the end the term after the last one.
    pub struct Cells<'a>(ManuallyDrop<Term>, PhantomData<&'a Term>);
    impl<'a> Cells<'a> {
        // SAFETY: these copy the bits of something that lives as long as 'a, and do not free it.
        pub fn new(t: &'a Term) -> Self { Cells(t.shallow(), PhantomData) }
        fn of(l: &'a List) -> Self { Cells(ManuallyDrop::new(Term::Cons(List(l.0))), PhantomData) }
        pub fn rest(&self) -> &Term { &self.0 }
        pub fn at_end(&self) -> bool { matches!(*self.0, Term::Nil) }
    }
    impl<'a> Iterator for Cells<'a> {
        type Item = Peek<'a>;
        #[inline(always)]
        fn next(&mut self) -> Option<Peek<'a>> {
            let Term::Cons(l) = &*self.0 else { return None };
            // SAFETY: as in `List::peek`.
            unsafe {
                let h = Peek(term(l.head_word()), PhantomData);
                self.0 = term(l.rest());
                Some(h)
            }
        }
    }

    /// The number of elements, piece by piece. None: it does not end with [].
    pub fn length(t: &Term) -> Option<usize> {
        let (mut n, mut at_) = (0, t.shallow());
        while let Term::Cons(l) = &*at_ {
            n += l.left() as usize;
            // SAFETY: as in `Cells`.
            at_ = unsafe { term((*at(l.row())).tail()) };
        }
        matches!(*at_, Term::Nil).then_some(n)
    }

    /// Elements for a list that may be long: they go to it by parts, with no big block to copy.
    #[derive(Default)]
    pub struct Pile { full: Vec<Vec<Term>>, last: Vec<Term> }
    impl Pile {
        #[inline]
        pub fn push(&mut self, t: Term) {
            if self.last.len() == 4096 { self.full.push(std::mem::replace(&mut self.last, Vec::with_capacity(4096))); }
            self.last.push(t);
        }
        pub fn pop_if(&mut self, f: impl Fn(&Term) -> bool) -> bool {
            if self.last.is_empty() { let Some(l) = self.full.pop() else { return false }; self.last = l; }
            let yes = f(self.last.last().unwrap());
            if yes { self.last.pop(); }
            yes
        }
        /// The elements, in parts.
        pub fn parts(mut self) -> impl Iterator<Item = Vec<Term>> { self.full.push(self.last); self.full.into_iter() }
        pub fn list(mut self, tail: Term) -> Term {
            let mut l = build(self.last, tail);
            while let Some(part) = self.full.pop() { l = build(part, l); }
            l
        }
    }

    /// A list with exactly the memory it needs.
    pub fn build(mut items: Vec<Term>, tail: Term) -> Term {
        let text = items.iter().all(|t| matches!(t, Term::Int(0..=255)));
        // SAFETY: each element is read once, and the vector does not have them any more.
        unsafe {
            let n = items.len();
            items.set_len(0);
            pieces(n, text, tail, |i| word(std::ptr::read(items.as_ptr().add(i))))
        }
    }
    pub fn text(bytes: &[u8], tail: Term) -> Term { pieces(bytes.len(), true, tail, |i| bytes[i] as u64) }

    #[inline(always)]
    fn pieces(n: usize, text: bool, tail: Term, item: impl Fn(usize) -> u64) -> Term {
        let (mut tail, mut end) = (word(tail), n);
        // SAFETY: the blocks have the size for what is put in them.
        unsafe {
            while end > 0 {
                let n = end.min(if text { (FULL - 1) * 8 } else { FULL - 1 });
                let mut r = Row { count: 1, len: n as u8, cap: 0, text, time: CLOCK, data: 0 };
                if tail != NIL || n > if text { 8 } else { 1 } {
                    let cap = needs(n, text);
                    let p = block(cap);
                    *p = tail;
                    (r.cap, r.data) = (cap as u8, p as u64);
                }
                for i in 0..n { r.set(i, item(end - 1 - i)); }
                end -= n;
                super::fiber::work(n * 2);
                tail = List::new(new_row(r), n as u32).word();
            }
            Term::from_raw(take(tail))
        }
    }

    /// `lists:reverse(a, b)`. `a` must end with []. The pieces that nobody else has are turned where they are.
    pub fn reverse(a: Term, b: Term) -> Term {
        // SAFETY: `from` and `to` own their references, and each one that is copied is counted.
        unsafe {
            let (mut from, mut to) = (word(a), word(b));
            while tag(from) == kind::CONS {
                let (row, left) = (from as u32, (from >> 32) as u32 & 0xff);
                let x = &mut *at(row);
                if left <= 4 && tag(to) == kind::CONS {
                    // Few: better with the others than in a piece of their own.
                    let (h, t) = List(from & VALUE).pop();
                    (from, to) = (word_of(t), cons(h, raw(to)).word());
                } else if x.count > 1 {
                    let (n, text) = (left as usize, x.text);
                    let mut r = Row { count: 1, len: left as u8, cap: 0, text, time: CLOCK, data: 0 };
                    if to != NIL || n > if text { 8 } else { 1 } {
                        let cap = needs(n, text);
                        let p = block(cap);
                        *p = to;
                        (r.cap, r.data) = (cap as u8, p as u64);
                    }
                    for i in 0..n { r.set(i, copy_word(x.get(n - 1 - i))); }
                    from = copy_word(x.tail());
                    x.count -= 1;
                    to = List::new(new_row(r), left).word();
                } else {
                    x.trim(left);
                    let (rest, n) = (x.tail(), left as usize);
                    if x.cap == 0 && to != NIL { x.resize(needs(n, x.text), x.text); }
                    if x.text { std::slice::from_raw_parts_mut(x.slots() as *mut u8, n).reverse(); } else { std::slice::from_raw_parts_mut(x.slots(), n).reverse(); }
                    if x.cap > 0 { *(x.data as *mut u64) = to; }
                    (from, to) = (rest, from);
                }
            }
            Term::from_raw(take(to))
        }
    }

    /// Whether a list has an atom or an integer. None if they have to be compared one by one.
    pub fn has(t: &Term, key: &Term) -> Option<bool> {
        let key = match key { Term::Int(n) if *n << 4 >> 4 == *n => *n as u64 & VALUE, Term::Atom(a) => (kind::ATOM as u64) << 60 | *a as u64, _ => return None };
        let mut rest = t.shallow();
        while let Term::Cons(l) = &*rest {
            // SAFETY: as in `Cells`.
            unsafe {
                let (x, n) = (&mut *at(l.row()), l.left() as usize);
                let found = if x.text { key < 256 && std::slice::from_raw_parts(x.slots() as *const u8, n).contains(&(key as u8)) } else { std::slice::from_raw_parts(x.slots(), n).contains(&key) };
                if found { return Some(true); }
                rest = term(x.tail());
            }
        }
        matches!(*rest, Term::Nil).then_some(false)
    }

    /// `a ++ b`. The pieces of `a` that nobody else has stay where they are, and only the last one
    /// changes: it gets the elements of a small `b`, or `b` as its tail. The others are copied.
    /// `a` must end with [].
    pub fn append(a: Term, b: Term) -> Term {
        if matches!(b, Term::Nil) { return a; }
        if matches!(a, Term::Nil) { return b; }
        // SAFETY: `place` is `a` or the tail in a block that does not change until the next one is found.
        unsafe {
            let mut a = word(a);
            let mut place: *mut u64 = &mut a;
            loop {
                let (row, left) = (*place as u32, (*place >> 32) as u32 & 0xff);
                let x = &mut *at(row);
                if x.count > 1 {
                    // The end of both: one new piece with all.
                    if let Term::Cons(l) = &b {
                        let y = &mut *at(l.row());
                        let (n, m, text) = (left as usize, l.left() as usize, x.text && y.text);
                        if x.tail() == NIL && y.tail() == NIL && needs(n + m, text) <= FULL {
                            let mut r = Row { count: 1, len: (n + m) as u8, cap: 0, text, time: CLOCK, data: 0 };
                            if n + m > r.room() {
                                let cap = needs(n + m, text);
                                let p = block(cap);
                                *p = NIL;
                                (r.cap, r.data) = (cap as u8, p as u64);
                            }
                            for i in 0..m { r.set(i, copy_word(y.get(i))); }
                            for i in 0..n { r.set(m + i, copy_word(x.get(i))); }
                            x.count -= 1;
                            *place = List::new(new_row(r), (n + m) as u32).word();
                            return Term::from_raw(take(a));
                        }
                    }
                    *place = duplicate(x, left).word();
                    x.count -= 1;
                    continue;
                }
                x.trim(left);
                if x.tail() != NIL { place = x.data as *mut u64; continue; }
                if let Term::Cons(l) = &b {
                    let y = &mut *at(l.row());
                    let (n, m) = (left as usize, l.left() as usize);
                    let text = x.text && y.text;
                    if y.tail() == NIL && needs(n + m, text) <= FULL {
                        if text != x.text || n + m > x.room() {
                            let cap = needs(n + m, text);
                            x.resize(if !x.recent() { cap } else if cap <= 8 { 8 } else { FULL }, text);
                        }
                        let (p, size) = (x.slots() as *mut u8, if text { 1 } else { 8 });
                        std::ptr::copy(p, p.add(m * size), n * size);
                        for i in 0..m { x.set(i, copy_word(y.get(i))); }
                        x.len += m as u8;
                        *place = (kind::CONS as u64) << 60 | ((n + m) as u64) << 32 | row as u64;
                        return Term::from_raw(take(a));
                    }
                }
                if x.cap == 0 { x.resize(needs(left as usize, x.text), x.text); }
                *(x.data as *mut u64) = word(b);
                return Term::from_raw(take(a));
            }
        }
    }

    /// A copy of a piece, with the same tail.
    unsafe fn duplicate(x: &mut Row, left: u32) -> List {
        let (n, tail) = (left as usize, copy_word(x.tail()));
        let mut r = Row { count: 1, len: left as u8, cap: 0, text: x.text, time: CLOCK, data: 0 };
        if tail != NIL || n > r.room() {
            let cap = needs(n, x.text);
            let p = block(cap);
            *p = tail;
            (r.cap, r.data) = (cap as u8, p as u64);
        }
        for i in 0..n { r.set(i, copy_word(x.get(i))); }
        List::new(new_row(r), left)
    }

    // ---- the table

    /// Before any list.
    pub fn init() {
        // SAFETY: only zeros, for nobody else.
        unsafe {
            const _: () = assert!(ROWS * std::mem::size_of::<Row>() <= super::memory::TABLE);
            TABLE = super::memory::table() as *mut Row;
        }
    }

    /// A process gets its turn.
    #[inline(always)]
    pub fn turn() { unsafe { CLOCK = CLOCK.wrapping_add(1); } }

    /// Once a second, for part of the blocks that stopped growing: give them the exact size, and
    /// take them out of pages where few are left, so that the pages can go back to the system.
    pub fn cool() {
        // SAFETY: nobody is using a block between the turns of the processes.
        unsafe {
            // Also when no process runs, time goes on.
            CLOCK = CLOCK.wrapping_add(2);
            for _ in 0..TOP.min((TOP / 4).max(1 << 16)) {
                if NEXT >= TOP { NEXT = 0; }
                let x = &mut *at(NEXT);
                if !super::memory::present(x) { NEXT = (NEXT | PAGE_ROWS - 1) + 1; continue; }
                NEXT += 1;
                if x.count == 0 || x.cap == 0 || x.recent() || !super::memory::present(x.data as *const u8) { continue; }
                let cap = needs(x.len as usize, x.text);
                if cap < x.cap as usize || super::memory::sparse(x.data as *mut u8) { x.resize(cap, x.text); }
            }
        }
    }
}

/// Stacks for the native functions that may take long. Such a function stops in the middle, the other processes have their
/// turns, and it goes on from there: all in the thread of the VM, so that it uses terms and tables as any other.
pub mod fiber {
    use super::*;
    use std::ptr::null_mut;

    /// Address space, not memory: the pages come as they are used.
    const SIZE: usize = 256 << 20;
    /// A recursion deeper than this goes on in the stack of who called, which has more room but can not stop.
    const DEEP: usize = 256 << 10;
    /// About how many ns a function works between two looks at the clock, and before the turn of the others.
    const LOOK: isize = 100_000;
    const TURN: Duration = Duration::from_millis(1);

    type Work = Box<dyn FnOnce(&mut Vm, &[Term]) -> Result<Term, Exc>>;

    pub struct Fiber {
        pub idx: usize,
        /// Which function it is and its arguments, for the trace, once it stops. The arguments do not move in memory.
        pub call: (AtomId, AtomId),
        pub args: Vec<Term>,
        /// The table that it took out of the VM to work on it.
        pub table: Option<u64>,
        pub result: Option<Result<Term, Exc>>,
        given: *const [Term],
        work: Option<Work>,
        deep: Option<*mut dyn FnMut()>,
        vm: *mut Vm,
        stack: *mut u8,
        /// Where each side continues.
        inside: usize,
        outside: usize,
        /// From the first look at the clock.
        started: Option<Instant>,
    }

    /// The one that runs, if any, and the lowest address that it should use.
    static mut NOW: *mut Fiber = null_mut();
    static mut LOW: usize = 0;
    static mut LEFT: isize = isize::MAX;
    /// If more than 0, nobody stops.
    static mut HURRY: usize = 0;
    /// One to use again.
    static mut FREE: *mut u8 = null_mut();

    extern "C" {
        fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
        fn munmap(addr: *mut u8, len: usize) -> i32;
        fn mprotect(addr: *mut u8, len: usize, prot: i32) -> i32;
        fn madvise(addr: *mut u8, len: usize, what: i32) -> i32;
        /// Keep in `*from` where this stack is, and go on in the other one.
        fn kylix_switch(from: *mut usize, to: usize, vm: *mut Vm);
    }
    #[cfg(target_arch = "x86_64")]
    std::arch::global_asm!(".text", ".globl kylix_switch", "kylix_switch:",
        "push rbp", "push rbx", "push r12", "push r13", "push r14", "push r15",
        "mov [rdi], rsp", "mov rsp, rsi",
        "pop r15", "pop r14", "pop r13", "pop r12", "pop rbx", "pop rbp", "ret");
    #[cfg(target_arch = "aarch64")]
    std::arch::global_asm!(".text", ".globl kylix_switch", "kylix_switch:",
        "sub sp, sp, #160",
        "stp x19, x20, [sp]", "stp x21, x22, [sp, #16]", "stp x23, x24, [sp, #32]", "stp x25, x26, [sp, #48]",
        "stp x27, x28, [sp, #64]", "stp x29, x30, [sp, #80]", "stp d8, d9, [sp, #96]", "stp d10, d11, [sp, #112]",
        "stp d12, d13, [sp, #128]", "stp d14, d15, [sp, #144]",
        "mov x9, sp", "str x9, [x0]", "mov sp, x1",
        "ldp x19, x20, [sp]", "ldp x21, x22, [sp, #16]", "ldp x23, x24, [sp, #32]", "ldp x25, x26, [sp, #48]",
        "ldp x27, x28, [sp, #64]", "ldp x29, x30, [sp, #80]", "ldp d8, d9, [sp, #96]", "ldp d10, d11, [sp, #112]",
        "ldp d12, d13, [sp, #128]", "ldp d14, d15, [sp, #144]",
        "add sp, sp, #160", "ret");

    extern "C" fn first() -> ! {
        // SAFETY: `enter` put the fiber here, and does not come back to one that has a result.
        unsafe {
            let f = NOW;
            let work = (*f).work.take().unwrap();
            let result = work(&mut *(*f).vm, &*(*f).given);
            (*f).result = Some(result);
            kylix_switch(&raw mut (*f).inside, (*f).outside, (*f).vm);
        }
        unreachable!()
    }

    unsafe fn stack() -> *mut u8 {
        if !FREE.is_null() { return std::mem::replace(&mut *(&raw mut FREE), null_mut()); }
        let at = mmap(null_mut(), SIZE, 3, 0x4022, -1, 0); // MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE
        if at as isize == -1 { return null_mut(); }
        madvise(at, SIZE, 15); // MADV_NOHUGEPAGE
        mprotect(at, 4096, 0);
        at
    }

    impl Drop for Fiber {
        fn drop(&mut self) {
            // SAFETY: nobody runs there any more.
            unsafe { if FREE.is_null() { FREE = self.stack; } else { munmap(self.stack, SIZE); } }
        }
    }

    /// Run it until it has a result or stops.
    fn enter(vm: &mut Vm, f: &mut Fiber) {
        // SAFETY: one thread, and each side only runs when the other one waits in `kylix_switch`.
        unsafe {
            let before = (NOW, LOW, LEFT);
            f.vm = vm;
            loop {
                (NOW, LOW, LEFT) = (&raw mut *f, f.stack as usize + SIZE - DEEP, LOOK);
                f.started = None;
                kylix_switch(&raw mut f.outside, f.inside, vm);
                (NOW, LOW, LEFT) = before;
                match f.deep.take() { Some(work) => (*work)(), None => break }
            }
        }
    }

    /// Do what may take long, from a function of the VM. If it stops, the value here means nothing: see `Vm::began`.
    pub fn long(vm: &mut Vm, args: &[Term], work: impl FnOnce(&mut Vm, &[Term]) -> Result<Term, Exc> + 'static) -> Result<Term, Exc> {
        // SAFETY: `args` stay where they are, see `Vm::began`.
        unsafe {
            if !NOW.is_null() { return work(vm, args); }
            // The machine code has the arguments in registers. After an error it calls again as the others do.
            if !vm.may_stop { return Err(vm.make_error("badarg")); }
            let stack = stack();
            if stack.is_null() { return work(vm, args); }
            let mut f = Box::new(Fiber {
                idx: vm.current.unwrap(), call: (0, 0), args: vec![], table: None, result: None, given: args, work: Some(Box::new(work)), deep: None,
                vm, stack, inside: 0, outside: 0, started: None,
            });
            // What `kylix_switch` takes from the stack: all the registers, and where to go. A function starts with 8 bytes over a multiple of 16.
            let top = (stack as usize + SIZE - 256) as *mut usize;
            #[cfg(target_arch = "x86_64")]
            { *top.add(8) = first as *const () as usize; f.inside = top.add(2) as usize; }
            #[cfg(target_arch = "aarch64")]
            { *top.add(11) = first as *const () as usize; f.inside = top as usize; }
            enter(vm, &mut f);
            if let Some(r) = f.result.take() { return r; }
            vm.fibers.push(f);
            vm.began = true;
            Ok(Term::Nil)
        }
    }

    /// Tell that about `n` ns of work were done. Here the function may stop.
    #[inline(always)]
    pub fn work(n: usize) {
        // SAFETY: one thread.
        unsafe { LEFT -= n as isize; if LEFT < 0 { look(); } }
    }

    #[cold]
    #[inline(never)]
    fn look() {
        // SAFETY: as in `enter`.
        unsafe {
            LEFT = LOOK;
            if NOW.is_null() { LEFT = isize::MAX; return; }
            let f = NOW;
            let now = Instant::now();
            if HURRY == 0 && now - *(*f).started.get_or_insert(now) >= TURN { kylix_switch(&raw mut (*f).inside, (*f).outside, (*f).vm); }
        }
    }

    pub fn inside() -> bool { unsafe { !NOW.is_null() } }

    /// The same for `n` ns of work in each step `i` of a loop, in groups.
    #[inline(always)]
    pub fn each(i: usize, n: usize) { if i & 63 == 63 { work(n * 64); } }

    /// Whether a recursion is deep enough to go on in the other stack, with `there`.
    #[inline(always)]
    pub fn deep() -> bool {
        let mark = 0u8;
        // SAFETY: only read.
        (&raw const mark as usize) < unsafe { LOW }
    }

    #[cold]
    #[inline(never)]
    pub fn there<R>(work: impl FnOnce() -> R) -> R {
        let (mut work, mut result) = (Some(work), None);
        let mut run = || result = Some(work.take().unwrap()());
        // SAFETY: this waits until it is done.
        unsafe {
            let f = NOW;
            (*f).deep = Some(std::mem::transmute::<*mut dyn FnMut(), *mut dyn FnMut()>(&mut run as &mut dyn FnMut()));
            kylix_switch(&raw mut (*f).inside, (*f).outside, (*f).vm);
        }
        result.unwrap()
    }

    /// The function that runs took this table out of the VM.
    pub fn takes(table: Option<u64>) {
        // SAFETY: one thread.
        unsafe { if !NOW.is_null() { (*NOW).table = table; } }
    }

    impl Vm {
        /// After a call of a native function that stopped: it goes on in the next turns of the process, that is left as if
        /// the function had returned.
        pub fn began(&mut self, idx: usize, call: (AtomId, AtomId), args: Vec<Term>, tail: Tail) -> Result<Option<StepOutcome>, Exc> {
            self.began = false;
            let f = self.fibers.last_mut().unwrap();
            (f.call, f.args) = (call, args);
            let Some(out) = self.end_call(idx, tail) else { return Ok(Some(StepOutcome::Yield)) };
            // It was the last thing to do.
            let i = self.fibers.len() - 1;
            self.finish_fiber(i);
            self.procs[idx].x[0] = self.fiber_result(i).unwrap()?;
            Ok(Some(match out { StepOutcome::Done(_) => StepOutcome::Done(self.procs[idx].x[0].clone()), out => out }))
        }

        fn fiber_result(&mut self, i: usize) -> Option<Result<Term, Exc>> {
            self.fibers[i].result.as_ref()?;
            let mut f = self.fibers.swap_remove(i);
            Some(f.result.take().unwrap().map_err(|e| self.bif_error(f.call.0, f.call.1, &f.args, e)))
        }

        /// A turn for the function where a process stopped. None: there is still work.
        pub fn go_on(&mut self, idx: usize) -> Option<Result<Term, Exc>> {
            let i = self.fibers.iter().position(|f| f.idx == idx)?;
            if self.fibers[i].result.is_none() {
                let mut f = self.fibers.swap_remove(i);
                self.current = Some(idx);
                enter(self, &mut f);
                self.fibers.push(f);
                return self.fiber_result(self.fibers.len() - 1);
            }
            self.fiber_result(i)
        }

        /// All that is left, at once: somebody else needs it now.
        pub fn finish_fiber(&mut self, i: usize) {
            if self.fibers[i].result.is_some() { return; }
            let mut f = self.fibers.swap_remove(i);
            let current = self.current.replace(f.idx);
            // SAFETY: one thread.
            unsafe { HURRY += 1; }
            enter(self, &mut f);
            unsafe { HURRY -= 1; }
            self.current = current;
            self.fibers.push(f);
            let last = self.fibers.len() - 1;
            self.fibers.swap(i, last);
        }
    }
}

// ============================================================================
// 1. Arbitrary-Precision Signed Integer (BigInt)
// ============================================================================

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BigInt {
    pub neg: bool,
    pub limbs: Vec<u32>, // little-endian base 2^32, no trailing zeros
}

impl BigInt {
    pub fn zero() -> Self { Self { neg: false, limbs: Vec::new() } }

    pub fn from_i128(v: i128) -> Self {
        if v == 0 { return Self::zero(); }
        let neg = v < 0;
        let mag: u128 = if neg { v.wrapping_neg() as u128 } else { v as u128 };
        Self::from_u128(neg, mag)
    }

    pub fn from_u128(neg: bool, mut mag: u128) -> Self {
        if mag == 0 { return Self::zero(); }
        let mut limbs = Vec::new();
        while mag > 0 {
            limbs.push((mag & 0xFFFF_FFFF) as u32);
            mag >>= 32;
        }
        Self { neg, limbs }
    }

    /// The most bits that one may have, as in OTP: with more, an operation fails with system_limit.
    pub const MOST: usize = 65535 * 64;

    pub fn from_be_unsigned(bytes: &[u8]) -> Self {
        let mut r = Self { neg: false, limbs: bytes.rchunks(4).map(|w| w.iter().fold(0, |n, b| n << 8 | *b as u32)).collect() };
        r.norm();
        r
    }

    pub fn from_be_signed(bytes: &[u8]) -> Self {
        if bytes.is_empty() { return Self::zero(); }
        let neg = (bytes[0] & 0x80) != 0;
        if !neg {
            return Self::from_be_unsigned(bytes);
        }
        // Two's complement: -( (~bytes) + 1 )
        let inv: Vec<u8> = bytes.iter().map(|x| !x).collect();
        let mag = Self::from_be_unsigned(&inv).add(&Self::from_i128(1));
        Self { neg: !mag.is_zero(), limbs: mag.limbs }
    }

    pub fn from_le_unsigned(neg: bool, bytes: &[u8]) -> Self {
        let mut limbs = Vec::new();
        let mut i = 0;
        while i < bytes.len() {
            let mut w: u32 = 0;
            for j in 0..4 {
                if i + j < bytes.len() {
                    w |= (bytes[i + j] as u32) << (8 * j);
                }
            }
            limbs.push(w);
            i += 4;
        }
        let mut r = Self { neg, limbs };
        r.norm();
        r
    }

    pub fn to_le_bytes(&self) -> Vec<u8> {
        if self.is_zero() { return vec![0]; }
        let mut out = Vec::with_capacity(self.limbs.len() * 4);
        for &w in &self.limbs {
            out.push((w & 0xFF) as u8);
            out.push(((w >> 8) & 0xFF) as u8);
            out.push(((w >> 16) & 0xFF) as u8);
            out.push(((w >> 24) & 0xFF) as u8);
        }
        while out.len() > 1 && *out.last().unwrap() == 0 {
            out.pop();
        }
        out
    }

    pub fn to_be_unsigned_bytes(&self) -> Vec<u8> {
        let mut le = self.to_le_bytes();
        le.reverse();
        le
    }

    pub fn is_zero(&self) -> bool { self.limbs.is_empty() }

    pub fn norm(&mut self) {
        while self.limbs.last() == Some(&0) {
            self.limbs.pop();
        }
        if self.limbs.is_empty() {
            self.neg = false;
        }
    }

    pub fn to_i128(&self) -> Option<i128> {
        if self.limbs.len() > 4 { return None; }
        let mut mag: u128 = 0;
        for (i, &w) in self.limbs.iter().enumerate() {
            mag |= (w as u128) << (32 * i);
        }
        if self.neg {
            if mag == (1u128 << 127) {
                Some(i128::MIN)
            } else if mag < (1u128 << 127) {
                Some(-(mag as i128))
            } else {
                None
            }
        } else if mag <= i128::MAX as u128 {
            Some(mag as i128)
        } else {
            None
        }
    }

    pub fn to_f64(&self) -> f64 {
        let mut v = 0.0f64;
        for &w in self.limbs.iter().rev() {
            v = v * 4294967296.0 + (w as f64);
        }
        if self.neg { -v } else { v }
    }

    pub fn neg(&self) -> Self {
        if self.is_zero() { return Self::zero(); }
        Self { neg: !self.neg, limbs: self.limbs.clone() }
    }

    pub fn abs(&self) -> Self {
        Self { neg: false, limbs: self.limbs.clone() }
    }

    fn cmp_mag(a: &[u32], b: &[u32]) -> Ordering {
        if a.len() != b.len() { return a.len().cmp(&b.len()); }
        for i in (0..a.len()).rev() {
            if a[i] != b[i] { return a[i].cmp(&b[i]); }
        }
        Ordering::Equal
    }

    fn add_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let n = a.len().max(b.len());
        let mut out = Vec::with_capacity(n + 1);
        let mut carry: u64 = 0;
        for i in 0..n {
            let av = *a.get(i).unwrap_or(&0) as u64;
            let bv = *b.get(i).unwrap_or(&0) as u64;
            let s = av + bv + carry;
            out.push(s as u32);
            carry = s >> 32;
        }
        if carry > 0 { out.push(carry as u32); }
        out
    }

    // Assumes |a| >= |b|
    fn sub_mag(a: &[u32], b: &[u32]) -> Vec<u32> {
        let mut out = Vec::with_capacity(a.len());
        let mut borrow: i64 = 0;
        for i in 0..a.len() {
            let av = a[i] as i64;
            let bv = *b.get(i).unwrap_or(&0) as i64;
            let mut d = av - bv - borrow;
            if d < 0 {
                d += 1i64 << 32;
                borrow = 1;
            } else {
                borrow = 0;
            }
            out.push(d as u32);
        }
        while out.last() == Some(&0) { out.pop(); }
        out
    }

    pub fn add(&self, o: &Self) -> Self {
        if self.neg == o.neg {
            let mut r = Self { neg: self.neg, limbs: Self::add_mag(&self.limbs, &o.limbs) };
            r.norm();
            r
        } else {
            match Self::cmp_mag(&self.limbs, &o.limbs) {
                Ordering::Equal => Self::zero(),
                Ordering::Greater => {
                    let mut r = Self { neg: self.neg, limbs: Self::sub_mag(&self.limbs, &o.limbs) };
                    r.norm();
                    r
                }
                Ordering::Less => {
                    let mut r = Self { neg: o.neg, limbs: Self::sub_mag(&o.limbs, &self.limbs) };
                    r.norm();
                    r
                }
            }
        }
    }

    pub fn sub(&self, o: &Self) -> Self { self.add(&o.neg()) }

    pub fn mul(&self, o: &Self) -> Self {
        if self.is_zero() || o.is_zero() { return Self::zero(); }
        // By 64 bits at a time.
        let wide = |v: &[u32]| -> Vec<u64> { v.chunks(2).map(|w| w[0] as u64 | (*w.get(1).unwrap_or(&0) as u64) << 32).collect() };
        let (a, b) = (wide(&self.limbs), wide(&o.limbs));
        let mut out = vec![0u64; a.len() + b.len()];
        for (i, x) in a.iter().enumerate() {
            let mut carry = 0;
            for (to, y) in out[i..].iter_mut().zip(&b) {
                let n = *x as u128 * *y as u128 + *to as u128 + carry as u128;
                (*to, carry) = (n as u64, (n >> 64) as u64);
            }
            out[i + b.len()] = carry;
        }
        let mut r = Self { neg: self.neg != o.neg, limbs: out.into_iter().flat_map(|w| [w as u32, (w >> 32) as u32]).collect() };
        r.norm();
        r
    }

    /// `self = self * by + more`
    fn mul_add(&mut self, by: u32, more: u32) {
        let mut carry = more as u64;
        for w in &mut self.limbs { let n = *w as u64 * by as u64 + carry; (*w, carry) = (n as u32, n >> 32); }
        if carry > 0 { self.limbs.push(carry as u32); }
    }

    /// Divide a number without sign, and give what is left.
    fn div_small(limbs: &mut Vec<u32>, by: u32) -> u32 {
        let mut left = 0;
        for w in limbs.iter_mut().rev() { let n = left << 32 | *w as u64; (*w, left) = ((n / by as u64) as u32, n % by as u64); }
        while limbs.last() == Some(&0) { limbs.pop(); }
        left as u32
    }

    pub fn bit_len(&self) -> usize {
        if self.limbs.is_empty() { return 0; }
        let top = *self.limbs.last().unwrap();
        (self.limbs.len() - 1) * 32 + (32 - top.leading_zeros() as usize)
    }

    pub fn get_bit(&self, bit: usize) -> bool {
        let w = bit / 32;
        let b = bit % 32;
        if w >= self.limbs.len() { false } else { ((self.limbs[w] >> b) & 1) != 0 }
    }

    pub fn set_bit(&mut self, bit: usize) {
        let w = bit / 32;
        let b = bit % 32;
        if w >= self.limbs.len() { self.limbs.resize(w + 1, 0); }
        self.limbs[w] |= 1u32 << b;
    }

    pub fn shl(&self, shift: usize) -> Self {
        if self.is_zero() || shift == 0 { return self.clone(); }
        let word_shift = shift / 32;
        let bit_shift = shift % 32;
        let mut out = vec![0u32; word_shift + self.limbs.len() + 1];
        let mut carry: u32 = 0;
        for (i, &w) in self.limbs.iter().enumerate() {
            if bit_shift == 0 {
                out[i + word_shift] = w;
            } else {
                out[i + word_shift] = (w << bit_shift) | carry;
                carry = w >> (32 - bit_shift);
            }
        }
        if carry > 0 { out[word_shift + self.limbs.len()] = carry; }
        let mut r = Self { neg: self.neg, limbs: out };
        r.norm();
        r
    }

    pub fn shr_trunc(&self, shift: usize) -> Self {
        if self.is_zero() || shift == 0 { return self.clone(); }
        let word_shift = shift / 32;
        let bit_shift = shift % 32;
        if word_shift >= self.limbs.len() { return Self::zero(); }
        let mut out = vec![0u32; self.limbs.len() - word_shift];
        for i in 0..out.len() {
            let lo = self.limbs[i + word_shift];
            let hi = *self.limbs.get(i + word_shift + 1).unwrap_or(&0);
            out[i] = if bit_shift == 0 { lo } else { (lo >> bit_shift) | (hi << (32 - bit_shift)) };
        }
        let mut r = Self { neg: self.neg, limbs: out };
        r.norm();
        r
    }

    pub fn div_rem(&self, o: &Self) -> Option<(Self, Self)> {
        if o.is_zero() { return None; }
        if Self::cmp_mag(&self.limbs, &o.limbs) == Ordering::Less { return Some((Self::zero(), self.clone())); }
        let (mut q, mut r);
        if let [d] = o.limbs[..] {
            q = self.limbs.clone();
            r = vec![Self::div_small(&mut q, d)];
        } else {
            // Knuth, volume 2, algorithm D: each digit is guessed from the first three, and is at most one more than it should.
            let shift = o.limbs[o.limbs.len() - 1].leading_zeros() as usize;
            let d = o.shl(shift).limbs;
            r = self.shl(shift).limbs;
            r.resize(self.limbs.len() + 1, 0);
            let n = d.len();
            q = vec![0; r.len() - n];
            for j in (0..q.len()).rev() {
                let top = (r[j + n] as u64) << 32 | r[j + n - 1] as u64;
                let (mut guess, mut left) = (top / d[n - 1] as u64, top % d[n - 1] as u64);
                while guess >> 32 > 0 || guess * d[n - 2] as u64 > (left << 32 | r[j + n - 2] as u64) {
                    (guess, left) = (guess - 1, left + d[n - 1] as u64);
                    if left >> 32 > 0 { break; }
                }
                let (mut carry, mut borrow) = (0u64, 0i64);
                for (w, d) in r[j..].iter_mut().zip(&d) {
                    carry += guess * *d as u64;
                    let x = *w as i64 - borrow - (carry as u32) as i64;
                    (*w, borrow, carry) = (x as u32, (x < 0) as i64, carry >> 32);
                }
                let x = r[j + n] as i64 - borrow - carry as i64;
                r[j + n] = x as u32;
                if x < 0 {
                    guess -= 1;
                    let mut carry = 0;
                    for (w, d) in r[j..].iter_mut().zip(&d) { carry += *w as u64 + *d as u64; *w = carry as u32; carry >>= 32; }
                    r[j + n] = r[j + n].wrapping_add(carry as u32);
                }
                q[j] = guess as u32;
            }
            let mut left = Self { neg: false, limbs: r };
            left.norm();
            r = left.shr_trunc(shift).limbs;
        }
        let (mut q, mut r) = (Self { neg: self.neg != o.neg, limbs: q }, Self { neg: self.neg, limbs: r });
        q.norm();
        r.norm();
        Some((q, r))
    }

    /// The most digits of a base that fit in 32 bits, and the power with as many.
    fn digits(base: u32) -> (usize, u32) {
        let mut most = (1, base);
        while let Some(n) = most.1.checked_mul(base) { most = (most.0 + 1, n); }
        most
    }

    pub fn to_radix_string(&self, base: u32) -> String {
        if self.is_zero() { return "0".to_string(); }
        let (n, power) = Self::digits(base);
        let (mut left, mut digits) = (self.limbs.clone(), vec![]);
        while !left.is_empty() {
            let mut part = Self::div_small(&mut left, power);
            for _ in 0..n {
                digits.push(char::from_digit(part % base, base).unwrap().to_ascii_uppercase());
                part /= base;
            }
        }
        while digits.last() == Some(&'0') { digits.pop(); }
        if self.neg { digits.push('-'); }
        digits.into_iter().rev().collect()
    }

    /// `x op y` of two integers, for an operation that is the same for each bit.
    pub fn bits(&self, o: &Self, op: impl Fn(u32, u32) -> u32) -> Self {
        // In two's complement: the bits of a negative one are those of its absolute value less one, changed.
        fn words(n: &BigInt) -> impl Iterator<Item = u32> + '_ {
            let (sign, mut borrow) = (if n.neg { !0 } else { 0 }, n.neg);
            n.limbs.iter().copied().chain(std::iter::repeat(0)).map(move |w| { let (w, b) = w.overflowing_sub(borrow as u32); borrow = b; w ^ sign })
        }
        let neg = op(if self.neg { !0 } else { 0 }, if o.neg { !0 } else { 0 }) != 0;
        let n = self.limbs.len().max(o.limbs.len()) + 1;
        let mut carry = neg;
        let limbs = words(self).zip(words(o)).take(n).map(|(x, y)| {
            let (w, c) = (op(x, y) ^ if neg { !0 } else { 0 }).overflowing_add(carry as u32);
            carry = c;
            w
        }).collect();
        let mut r = Self { neg, limbs };
        r.norm();
        r
    }

    /// Whether a text has more digits than any number.
    pub fn too_long(digits: usize, base: u32) -> bool { digits as f64 * (base as f64).log2() > (Self::MOST + 64) as f64 }

    pub fn from_radix_str(s: &str, base: u32) -> Option<Self> {
        let (neg, rest) = if let Some(r) = s.strip_prefix('-') {
            (true, r)
        } else if let Some(r) = s.strip_prefix('+') {
            (false, r)
        } else {
            (false, s)
        };
        if rest.is_empty() { return None; }
        let mut acc = Self::zero();
        let most = Self::digits(base).0;
        for part in rest.as_bytes().chunks(most) {
            let mut n = 0;
            for ch in part { n = n * base + (*ch as char).to_digit(base)?; }
            acc.mul_add(base.pow(part.len() as u32), n);
        }
        acc.norm();
        if neg && !acc.is_zero() { acc.neg = true; }
        Some(acc)
    }

    /// An integer in text, as list_to_integer and the like take it
    pub fn parse(text: &[u8], base: u32) -> Option<Term> {
        let text = std::str::from_utf8(text).ok()?;
        match i64::from_str_radix(text, base) {
            Ok(n) => Some(Term::Int(n)),
            Err(_) => Self::from_radix_str(text, base).map(Term::from_bigint),
        }
    }

    pub fn low_byte(&self) -> u8 {
        if self.is_zero() { return 0; }
        let lo = (self.limbs[0] & 0xFF) as u8;
        if self.neg { (0u8).wrapping_sub(lo) } else { lo }
    }
}

impl Ord for BigInt {
    fn cmp(&self, o: &Self) -> Ordering {
        match (self.neg, o.neg) {
            (true, false) => Ordering::Less,
            (false, true) => Ordering::Greater,
            (false, false) => Self::cmp_mag(&self.limbs, &o.limbs),
            (true, true) => Self::cmp_mag(&o.limbs, &self.limbs),
        }
    }
}

impl PartialOrd for BigInt {
    fn partial_cmp(&self, o: &Self) -> Option<Ordering> { Some(self.cmp(o)) }
}

// ============================================================================
// 2. Atom Table & Erlang Terms
// ============================================================================

pub type AtomId = u32;

/// Atoms with a constant id, for the BIFs that guards and hot code use.
macro_rules! fixed_atoms {
    ($($id:ident $name:literal)*) => {
        #[allow(non_camel_case_types, clippy::upper_case_acronyms)]
        enum Fixed { $($id),* }
        pub mod atom { $(pub const $id: super::AtomId = super::Fixed::$id as super::AtomId;)* }
        const FIXED_ATOMS: &[&str] = &[$($name),*];
    };
}
fixed_atoms! {
    FALSE "false" TRUE "true" ERLANG "erlang" ALL "all" INFINITY "infinity"
    ADD "+" SUB "-" MUL "*" DIV "div" REM "rem" BAND "band" BOR "bor" BXOR "bxor" BSL "bsl" BSR "bsr"
    EQ "==" NE "/=" EQ_EXACT "=:=" NE_EXACT "=/=" LT "<" LE "=<" GT ">" GE ">="
    NOT "not" AND "and" OR "or"
    IS_ATOM "is_atom" IS_BOOLEAN "is_boolean" IS_INTEGER "is_integer" IS_FLOAT "is_float" IS_NUMBER "is_number"
    IS_LIST "is_list" IS_TUPLE "is_tuple" IS_MAP "is_map" IS_BINARY "is_binary" IS_BITSTRING "is_bitstring"
    IS_PID "is_pid" IS_REFERENCE "is_reference" IS_PORT "is_port" IS_FUNCTION "is_function"
    HD "hd" TL "tl" LENGTH "length" ELEMENT "element" TUPLE_SIZE "tuple_size" MAP_SIZE "map_size"
    BYTE_SIZE "byte_size" BIT_SIZE "bit_size" IS_MAP_KEY "is_map_key" MAP_GET "map_get" SELF "self"
    IS_RECORD "is_record" DIVIDE "/" ERROR "error" EXIT "exit" THROW "throw" EXITED "EXIT"
    NONODE "nonode@nohost" EMPTY "" NULL "null"
    ABS "abs" ROUND "round" TRUNC "trunc" CEIL "ceil" FLOOR "floor"
    STRING "string" INTEGER "integer" FLOAT "float" BINARY "binary" APPEND "append" PRIVATE_APPEND "private_append"
    LITTLE "little" NATIVE "native" UTF8 "utf8" UTF16 "utf16" UTF32 "utf32" SIGNED "signed"
    ENSURE_AT_LEAST "ensure_at_least" ENSURE_EXACTLY "ensure_exactly" SKIP "skip" GET_TAIL "get_tail"
}

/// Hasher for keys that are small numbers.
#[derive(Default, Clone, Copy)]
pub struct IdHasher(u64);
impl std::hash::Hasher for IdHasher {
    fn finish(&self) -> u64 { self.0.rotate_left(26) }
    fn write(&mut self, bytes: &[u8]) {
        for part in bytes.chunks(8) {
            let mut word = [0; 8];
            word[..part.len()].copy_from_slice(part);
            self.write_u64(u64::from_le_bytes(word));
        }
    }
    fn write_u64(&mut self, n: u64) { self.0 = (self.0.rotate_left(5) ^ n).wrapping_mul(0x517c_c1b7_2722_0a95); }
    fn write_u32(&mut self, n: u32) { self.write_u64(n as u64); }
    fn write_usize(&mut self, n: usize) { self.write_u64(n as u64); }
}
pub type IdMap<K, V> = HashMap<K, V, std::hash::BuildHasherDefault<IdHasher>>;

pub struct AtomTable {
    /// The number of each atom, plus one, at the place that its name says or in the next ones. At most 3/4 full.
    by_name: Vec<AtomId>,
    /// With the first 8 bytes of each name, which nearly always decide a comparison.
    by_id: Vec<(u64, &'static str)>,
    /// The bytes of the names, and the rest of the last block with them: one after the other, in blocks of 4 KB.
    names: usize,
    room: &'static mut [u8],
    /// The nodes whose pids are known.
    pub nodes: dist::Nodes,
}

impl AtomTable {
    pub fn new() -> Self {
        let mut t = Self { by_name: vec![0; 2048], by_id: Vec::new(), names: 0, room: &mut [], nodes: dist::Nodes::new(atom::NONODE) };
        for name in FIXED_ATOMS { t.intern(name); }
        // Pre-intern common atoms
        for name in [
            "false", "true", "ok", "error", "undefined", "throw", "exit",
            "badarg", "badarith", "badmatch", "case_clause", "if_clause",
            "function_clause", "try_clause", "badfun", "badarity", "undef",
            "badrecord", "badmap", "badkey", "bad_filter", "bad_generator",
            "bad_generators", "else_clause", "normal", "EXIT", "none",
            "erlang", "lists", "maps", "binary", "unicode", "string", "sets",
            "proplists", "filename", "file", "filelib", "io", "io_lib", "math",
            "code", "ets", "os", "timer", "module", "exports", "attributes",
            "compile", "md5", "all", "utf8", "utf16", "utf32", "big", "little",
            "native", "signed", "unsigned", "integer", "float", "bitstring",
            "append", "private_append", "nonode@nohost", "otp_release",
            "version", "external", "auto_local", "novalue", "noproc",
            "kylix_vm", "minor_version", "deterministic", "ordered", "reversed",
            "global", "leading", "trailing", "both", "standard_io",
            "standard_error", "set", "ordered_set", "bag", "duplicate_bag",
            "named_table", "public", "protected", "private", "millisecond",
            "microsecond", "nanosecond", "second",
        ] {
            t.intern(name);
        }
        t
    }

    pub fn intern(&mut self, name: &str) -> AtomId {
        let mut at = match self.find(name) { Ok(id) => return id, Err(at) => at };
        let id = self.by_id.len() as AtomId;
        if self.room.len() < name.len() { self.room = Box::leak(vec![0; name.len().max(4096)].into_boxed_slice()); }
        let (own, rest) = std::mem::take(&mut self.room).split_at_mut(name.len());
        self.room = rest;
        own.copy_from_slice(name.as_bytes());
        // SAFETY: the same bytes as those of `name`. Atoms are never collected.
        let name: &'static str = unsafe { std::str::from_utf8_unchecked(own) };
        self.names += name.len();
        let mut start = [0; 8];
        let n = name.len().min(8);
        start[..n].copy_from_slice(&name.as_bytes()[..n]);
        self.by_id.push((u64::from_be_bytes(start), name));
        if self.by_id.len() * 4 > self.by_name.len() * 3 {
            self.by_name = vec![0; self.by_name.len() * 2];
            for (i, (_, name)) in self.by_id.iter().enumerate() {
                if let Err(at) = self.find(name) { self.by_name[at] = i as AtomId + 1; }
            }
            at = usize::MAX;
        }
        if at != usize::MAX { self.by_name[at] = id + 1; }
        ATOM_NAMES.set(self.by_id.as_ptr());
        id
    }

    pub fn get(&self, id: AtomId) -> &'static str {
        self.by_id[id as usize].1
    }

    /// The memory of the table: all it has, and what is used.
    pub fn memory(&self) -> (usize, usize) {
        let (entry, index) = (std::mem::size_of::<(u64, &str)>(), self.by_name.len() * std::mem::size_of::<AtomId>());
        (self.names + self.room.len() + self.by_id.capacity() * entry + index, self.names + self.by_id.len() * entry + index)
    }

    pub fn lookup(&self, name: &str) -> Option<AtomId> {
        self.find(name).ok()
    }

    /// The number of an atom, or the free place for it.
    fn find(&self, name: &str) -> Result<AtomId, usize> {
        let mut h = IdHasher::default();
        std::hash::Hasher::write(&mut h, name.as_bytes());
        let mut at = std::hash::Hasher::finish(&h) as usize & (self.by_name.len() - 1);
        loop {
            match self.by_name[at] {
                0 => return Err(at),
                id if self.by_id[id as usize - 1].1 == name => return Ok(id - 1),
                _ => at = (at + 1) & (self.by_name.len() - 1),
            }
        }
    }
}

/// A bitstring. A short one is a single block: this and then its bytes, which most texts need no
/// more than. The others are a part of some shared bytes, a `Slice` after this.
#[repr(C)]
struct BinHead {
    count: std::cell::Cell<u32>,
    /// The bits of a short one, or `SLICE`.
    bits: u32,
}

struct Slice { bytes: Rc<Bytes>, bit_offset: usize, bit_len: usize }

/// The bytes that binaries share, and `BinVal::grow` changes. How many there are in all is what erlang:memory(binary) tells.
struct Bytes(std::cell::UnsafeCell<Vec<u8>>);

thread_local! { pub static SHARED_BYTES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) }; }

impl Bytes {
    fn new(v: Vec<u8>) -> Rc<Self> { SHARED_BYTES.set(SHARED_BYTES.get() + v.capacity()); Rc::new(Bytes(v.into())) }

    // SAFETY: only `grow` changes them, when nobody holds what this gives.
    #[inline(always)]
    fn get(&self) -> &Vec<u8> { unsafe { &*self.0.get() } }
}

impl Drop for Bytes { fn drop(&mut self) { SHARED_BYTES.set(SHARED_BYTES.get().saturating_sub(self.get().capacity())); } }

const SLICE: u32 = u32::MAX;
/// The most bytes of a short one, as in ERTS.
const SHORT: usize = 64;

pub struct BinVal(std::ptr::NonNull<BinHead>);

impl BinVal {
    fn layout(bits: u32) -> std::alloc::Layout {
        let size = if bits == SLICE { std::mem::size_of::<Slice>() } else { bits.div_ceil(8) as usize };
        std::alloc::Layout::from_size_align(8 + size, 8).unwrap()
    }

    /// A block with its first owner and nothing after the head.
    #[inline]
    fn alloc(bits: u32) -> Self {
        let layout = Self::layout(bits);
        // SAFETY: the size is never zero, and the head is written before anything reads it.
        unsafe {
            let Some(head) = std::ptr::NonNull::new(std::alloc::alloc(layout) as *mut BinHead) else { std::alloc::handle_alloc_error(layout) };
            head.write(BinHead { count: std::cell::Cell::new(1), bits });
            Self(head)
        }
    }

    #[inline(always)]
    fn bits(&self) -> u32 { unsafe { self.0.as_ref().bits } }

    /// What follows the head.
    #[inline(always)]
    fn body(&self) -> *mut u8 { unsafe { (self.0.as_ptr() as *mut u8).add(8) } }

    /// None for a short one.
    #[inline(always)]
    fn slice(&self) -> Option<&Slice> {
        // SAFETY: `bits` tells what the body is, from `alloc` until the last owner drops it.
        if self.bits() == SLICE { Some(unsafe { &*(self.body() as *const Slice) }) } else { None }
    }

    fn short(bytes: &[u8], bits: usize) -> Self {
        let new = Self::alloc(bits as u32);
        // SAFETY: the body has room for the bytes of `bits`, and `bytes` has at least those.
        unsafe { std::ptr::copy_nonoverlapping(bytes[..bits.div_ceil(8)].as_ptr(), new.body(), bits.div_ceil(8)); }
        new
    }

    /// The same, from words. Blocks have the size of a multiple of 16, with the head: there is room for the last word.
    #[inline]
    unsafe fn words(words: *const u64, bits: usize) -> Self {
        let (new, mut i) = (Self::alloc(bits as u32), 0);
        loop {
            (new.body() as *mut u64).add(i).write(*words.add(i));
            i += 1;
            if i * 64 >= bits { return new; }
        }
    }

    fn shared(bytes: Rc<Bytes>, bit_offset: usize, bit_len: usize) -> Self {
        let new = Self::alloc(SLICE);
        // SAFETY: the body has the size and the alignment of a Slice.
        unsafe { (new.body() as *mut Slice).write(Slice { bytes, bit_offset, bit_len }); }
        new
    }

    pub fn copy(bytes: &[u8]) -> Self {
        if bytes.len() <= SHORT { Self::short(bytes, bytes.len() * 8) } else { Self::from_bytes(bytes.to_vec()) }
    }

    /// The first bits of some bytes.
    pub fn new(bytes: Vec<u8>, bit_len: usize) -> Self {
        if bit_len <= SHORT * 8 { Self::short(&bytes, bit_len) } else { Self::shared(Bytes::new(bytes), 0, bit_len) }
    }

    pub fn from_bytes(v: Vec<u8>) -> Self {
        let bit_len = v.len() * 8;
        Self::new(v, bit_len)
    }

    pub fn copy_of(b: &[u8]) -> Self { if b.len() <= SHORT { Self::short(b, b.len() * 8) } else { Self::from_bytes(b.to_vec()) } }

    /// A part of this one, which shares the bytes unless it is short.
    pub fn part(&self, from: usize, bit_len: usize) -> Self {
        let start = self.bit_offset() + from;
        match self.slice() {
            Some(s) if bit_len > SHORT * 8 => Self::shared(s.bytes.clone(), start, bit_len),
            _ if start % 8 == 0 => Self::short(&self.bytes()[start / 8..], bit_len),
            _ => {
                let (from, shift, mut out) = (&self.bytes()[start / 8..], start % 8, [0u8; SHORT]);
                for (i, o) in out[..bit_len.div_ceil(8)].iter_mut().enumerate() { *o = from[i] << shift | from.get(i + 1).map_or(0, |b| b >> (8 - shift)); }
                Self::short(&out, bit_len)
            }
        }
    }

    /// The same for the last use of this one: it becomes the part, if no one else has it.
    fn into_part(self, from: usize, bit_len: usize) -> Self {
        // SAFETY: the count says that this is the only owner, and `bits` that the body is a Slice.
        unsafe {
            if self.bits() == SLICE && self.0.as_ref().count.get() == 1 && bit_len > SHORT * 8 {
                let s = &mut *(self.body() as *mut Slice);
                s.bit_offset += from;
                s.bit_len = bit_len;
                return self;
            }
        }
        self.part(from, bit_len)
    }

    /// The bytes that hold it, from `bit_offset` on.
    #[inline(always)]
    pub fn bytes(&self) -> &[u8] {
        match self.slice() {
            Some(s) => s.bytes.get(),
            // SAFETY: a short one has these bytes after its head.
            None => unsafe { std::slice::from_raw_parts(self.body(), self.bits().div_ceil(8) as usize) },
        }
    }

    #[inline(always)]
    pub fn bit_offset(&self) -> usize { self.slice().map_or(0, |s| s.bit_offset) }

    #[inline(always)]
    pub fn bit_len(&self) -> usize { self.slice().map_or(self.bits() as usize, |s| s.bit_len) }

    /// Whether it has the first bytes of its block and nothing comes after it there. More bytes can
    /// go after it, which no other binary sees: adding to the end does not copy what was there.
    /// A last byte with room is only for who has it alone, and `last` tells that it gives it up.
    fn can_grow(&self, last: bool) -> bool {
        // SAFETY: the block lives while it has owners.
        let alone = || last && unsafe { self.0.as_ref().count.get() } == 1;
        self.slice().is_some_and(|s| s.bit_offset == 0 && s.bit_len.div_ceil(8) == s.bytes.get().len() && (s.bit_len % 8 == 0 || alone() && Rc::strong_count(&s.bytes) == 1))
    }

    /// This one followed by more bytes, that have its last one when that had room, and its new length. The same
    /// block, if nobody else has it.
    /// Safety: `can_grow`, and no reference to the bytes is in use.
    unsafe fn grow(self, more: &[u8], bit_len: usize) -> Self {
        let s = self.body() as *mut Slice;
        let bytes = &mut *(&(*s).bytes).0.get();
        let before = bytes.capacity();
        bytes.truncate((*s).bit_len / 8);
        bytes.extend_from_slice(more);
        SHARED_BYTES.set(SHARED_BYTES.get() + bytes.capacity() - before);
        if self.0.as_ref().count.get() == 1 { (*s).bit_len = bit_len; return self; }
        Self::shared((*s).bytes.clone(), 0, bit_len)
    }

    pub fn is_byte_aligned(&self) -> bool {
        self.bit_offset() % 8 == 0 && self.bit_len() % 8 == 0
    }

    /// The bytes of a binary that starts at a byte boundary.
    pub fn as_slice(&self) -> &[u8] { &self.bytes()[self.bit_offset() / 8..][..self.bit_len() / 8] }

    /// Its bytes, copied only if they do not start at a byte boundary.
    pub fn aligned(&self) -> std::borrow::Cow<'_, [u8]> {
        if self.is_byte_aligned() { self.as_slice().into() } else { self.to_bytes_aligned().into() }
    }

    pub fn to_bytes_aligned(&self) -> Vec<u8> {
        if self.bit_offset() % 8 == 0 && self.bit_len() % 8 == 0 {
            let start = self.bit_offset() / 8;
            let len = self.bit_len() / 8;
            return self.bytes()[start..start + len].to_vec();
        }
        let nbytes = (self.bit_len() + 7) / 8;
        let mut out = vec![0u8; nbytes];
        for i in 0..self.bit_len() {
            if self.get_bit(i) {
                out[i / 8] |= 1 << (7 - (i % 8));
            }
        }
        out
    }

    pub fn get_bit(&self, idx: usize) -> bool {
        let abs = self.bit_offset() + idx;
        ((self.bytes()[abs / 8] >> (7 - (abs % 8))) & 1) != 0
    }

    pub fn cmp_bits(&self, o: &Self) -> Ordering {
        // The same block, or the same bytes of it: nothing to read.
        if self.bit_len() == o.bit_len() && self.bit_offset() == o.bit_offset() && std::ptr::eq(self.bytes().as_ptr(), o.bytes().as_ptr()) { return Ordering::Equal; }
        let min_len = self.bit_len().min(o.bit_len());
        let mut start = 0;
        if self.bit_offset() % 8 == 0 && o.bit_offset() % 8 == 0 {
            let n = min_len / 8;
            let c = self.bytes()[self.bit_offset() / 8..][..n].cmp(&o.bytes()[o.bit_offset() / 8..][..n]);
            if c != Ordering::Equal { return c; }
            start = n * 8;
        }
        for i in start..min_len {
            let a = self.get_bit(i);
            let b = o.get_bit(i);
            if a != b { return a.cmp(&b); }
        }
        self.bit_len().cmp(&o.bit_len())
    }
}

impl Clone for BinVal {
    #[inline(always)]
    fn clone(&self) -> Self {
        // SAFETY: the block lives while it has owners.
        let count = unsafe { &self.0.as_ref().count };
        count.set(count.get().checked_add(1).expect("too many references to a binary"));
        Self(self.0)
    }
}

impl Drop for BinVal {
    #[inline(always)]
    fn drop(&mut self) {
        // SAFETY: as above; the last owner frees what `alloc` and `shared` made.
        unsafe {
            let count = &self.0.as_ref().count;
            count.set(count.get() - 1);
            if count.get() > 0 { return; }
            if self.bits() == SLICE { std::ptr::drop_in_place(self.body() as *mut Slice); }
            std::alloc::dealloc(self.0.as_ptr() as *mut u8, Self::layout(self.bits()));
        }
    }
}

impl std::fmt::Debug for BinVal {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { write!(f, "Bin({:?}, {}, {})", self.bytes(), self.bit_offset(), self.bit_len()) }
}

#[derive(Clone, Debug)]
pub enum FunVal {
    Local {
        module: AtomId,
        /// Index of the code that created it, which may no longer be the current version.
        code: usize,
        entry_label: usize,
        arity: usize,
        env: Vec<Term>,
    },
    Export {
        module: AtomId,
        func: AtomId,
        arity: usize,
    },
    /// Of a version of the module that is not here, as those from other nodes may be. It can be
    /// kept, compared and sent, but not called.
    Unknown {
        module: AtomId,
        arity: usize,
        index: usize,
        uniq: i64,
        md5: Vec<u8>,
        env: Vec<Term>,
    },
}

impl FunVal {
    pub fn arity(&self) -> usize {
        match self { FunVal::Local { arity, .. } | FunVal::Export { arity, .. } | FunVal::Unknown { arity, .. } => *arity }
    }
}

#[derive(Clone, Debug)]
pub struct NativeRecVal {
    pub module: AtomId,
    pub name: AtomId,
    pub exported: bool,
    pub fields: BTreeMap<AtomId, Term>,
}

#[derive(Clone, Debug)]
pub struct BinMatchCtx {
    pub bin: BinVal,
    pub bit_pos: usize, // relative to bin (0..=bin.bit_len)
}

/// A tuple: one block with this and then its elements.
pub struct Tuple(std::ptr::NonNull<TupleHead>);

#[repr(C)]
struct TupleHead { count: std::cell::Cell<u32>, len: u32 }

impl Tuple {
    fn layout(len: usize) -> std::alloc::Layout { std::alloc::Layout::from_size_align(8 + len * std::mem::size_of::<Term>(), 8).unwrap() }

    /// With the elements that a function gives, which must not panic, in their order.
    #[inline(always)]
    fn with(len: usize, mut next: impl FnMut(usize) -> Term) -> Self { Self::with_raw(len, |i| next(i).into_raw()) }

    #[inline(always)]
    fn with_raw(len: usize, mut next: impl FnMut(usize) -> Raw) -> Self {
        // SAFETY: the size is never zero, and all is written before anything reads it.
        unsafe {
            let Some(head) = std::ptr::NonNull::new(std::alloc::alloc(Self::layout(len)) as *mut TupleHead) else { std::alloc::handle_alloc_error(Self::layout(len)) };
            head.write(TupleHead { count: std::cell::Cell::new(1), len: len as u32 });
            let first = head.add(1).as_ptr() as *mut Term;
            for i in 0..len { Term::store(first.add(i), next(i)); }
            Self(head)
        }
    }

    pub fn owners(&self) -> usize { unsafe { self.0.as_ref().count.get() as usize } }

    /// To change it, if no one else has it.
    #[inline(always)]
    fn get_mut(&mut self) -> Option<&mut [Term]> {
        // SAFETY: this is the only owner, and it is borrowed.
        if self.owners() == 1 { Some(unsafe { std::slice::from_raw_parts_mut(self.0.add(1).as_ptr() as *mut Term, self.0.as_ref().len as usize) }) } else { None }
    }

    /// To change it, or a copy of its own if someone else has it.
    pub fn make_mut(&mut self) -> &mut [Term] {
        if self.owners() > 1 { *self = Self::with(self.len(), |i| self[i].clone()); }
        self.get_mut().unwrap()
    }
}

impl From<Vec<Term>> for Tuple {
    fn from(v: Vec<Term>) -> Self { let mut v = v.into_iter(); Self::with(v.len(), |_| v.next().unwrap()) }
}

impl std::ops::Deref for Tuple {
    type Target = [Term];
    // SAFETY: the elements are there until the last owner drops it.
    #[inline(always)]
    fn deref(&self) -> &[Term] { unsafe { std::slice::from_raw_parts(self.0.add(1).as_ptr() as *const Term, self.0.as_ref().len as usize) } }
}

impl Clone for Tuple {
    #[inline(always)]
    fn clone(&self) -> Self { let c = unsafe { &self.0.as_ref().count }; c.set(c.get() + 1); Self(self.0) }
}

impl Drop for Tuple {
    #[inline(always)]
    fn drop(&mut self) {
        #[inline(never)]
        unsafe fn free(t: &mut Tuple) {
            let (len, first) = (t.len(), t.0.add(1).as_ptr() as *mut Term);
            for i in 0..len { if !(*first.add(i)).is_plain() { first.add(i).read().end(); } }
            std::alloc::dealloc(t.0.as_ptr() as *mut u8, Tuple::layout(len));
        }
        // SAFETY: the last owner frees it.
        unsafe {
            let c = &self.0.as_ref().count;
            c.set(c.get() - 1);
            if c.get() == 0 { free(self); }
        }
    }
}

impl std::fmt::Debug for Tuple {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { (**self).fmt(f) }
}

/// Those from Cons on share data and count references; see `kind`.
#[derive(Clone, Debug)]
#[repr(u8)]
pub enum Term {
    Int(i64),
    Float(f64),
    Atom(AtomId),
    Nil,
    Pid(u64),
    Port(u64),
    Ref(u64),
    CatchTag { is_try: bool, mod_id: u32, fail_pc: u32 },
    Cons(list::List),
    Tuple(Tuple),
    /// An integer that does not fit in `Int`.
    BigInt(Rc<BigInt>),
    Bin(BinVal),
    Map(Rc<TermMap>),
    Fun(Rc<FunVal>),
    NativeRec(Rc<NativeRecVal>),
    /// A reference that keeps something of the VM alive, freed with its last copy.
    Handle(Rc<Handle>),
    MatchCtx(Rc<RefCell<BinMatchCtx>>),
}

pub struct Handle { pub id: u64, pub resource: Resource }

pub enum Resource {
    Regex(Rc<kylix_bif::regex::Regex>),
    /// The values of atomics or counters, and whether they are signed.
    Atomics(RefCell<Vec<i64>>, bool),
    /// A caught exception: its class, how its stack trace starts and the return addresses.
    /// Few handlers look at the trace: `Vm::cook` makes the list for those.
    Stack(AtomId, Trace, Vec<(usize, usize)>),
    /// A reference of another node: the node in `dist::Nodes` and its numbers.
    Remote(usize, Vec<u32>),
    /// A state of the crypto module.
    Crypto(crypto_nif::State),
    /// A context or dictionary of the zstd module.
    Zstd(zstd_nif::State),
    /// A socket of the prim_socket / socket module.
    PrimSocket(Rc<RefCell<socket_nif::Sock>>),
    /// A raw file, until it is closed.
    File(RefCell<Option<crate::bundle::OpenFile>>),
    /// The bytes read ahead of a file.
    Buffer(RefCell<file_nif::Buffer>),
}

impl std::fmt::Debug for Handle {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { write!(f, "Handle({})", self.id) }
}

// Wrapper providing exact Erlang term ordering (for BTreeMap keys)
#[derive(Clone, Debug)]
#[repr(transparent)]
pub struct OrdTerm(pub Term);

impl OrdTerm {
    pub fn of(t: &Term) -> &OrdTerm {
        // SAFETY: OrdTerm is a transparent wrapper.
        unsafe { &*(t as *const Term as *const OrdTerm) }
    }
}

/// Entries in order, up to MOST, with a subtree before, between and after them; the leaves have none, and all are at the
/// same depth. A node is never empty, but only what is removed looks for the few that are left in it.
#[derive(Debug)]
pub struct MapNode { size: usize, items: Vec<Entry>, kids: Vec<Rc<MapNode>> }

/// An Erlang map, in the order of its keys: its entries together while they are few, and else a B-tree that shares what
/// a change leaves alone with its other versions.
#[derive(Debug)]
pub enum TermMap { Few(Vec<Entry>), Many(Rc<MapNode>) }
type Entry = (OrdTerm, Term);
/// As in OTP.
const FEW: usize = 32;

fn copy_items(v: &[Entry], room: usize) -> Vec<Entry> {
    let mut c = Vec::with_capacity(v.len() + room);
    c.extend(v.iter().map(|(k, v)| (OrdTerm(k.0.copy()), v.copy())));
    c
}

impl Clone for MapNode { fn clone(&self) -> Self { MapNode { size: self.size, items: copy_items(&self.items, 0), kids: self.kids.clone() } } }

impl MapNode {
    const MOST: usize = 16;
    const LEAST: usize = 4;

    fn new(items: Vec<Entry>, kids: Vec<Rc<MapNode>>) -> Rc<Self> { Rc::new(MapNode { size: items.len() + kids.iter().map(|k| k.size).sum::<usize>(), items, kids }) }

    #[inline]
    fn find(&self, key: &OrdTerm) -> Result<usize, usize> {
        self.items.binary_search_by(|e| match (&e.0.0, &key.0) { (Term::Int(a), Term::Int(b)) => a.cmp(b), _ => e.0.cmp(key) })
    }

    /// Insert or replace. If this node had no room, also what goes after it in the one above.
    fn insert(this: &mut Rc<Self>, key: OrdTerm, value: Term) -> (Option<Term>, Option<(Entry, Rc<Self>)>) {
        let node = Rc::make_mut(this);
        let (i, entry, kid) = match node.find(&key) {
            Ok(i) => return (Some(std::mem::replace(&mut node.items[i].1, value)), None),
            Err(i) if node.kids.is_empty() => (i, (key, value), None),
            Err(i) => match Self::insert(&mut node.kids[i], key, value) {
                (None, Some((entry, kid))) => (i, entry, Some(kid)),
                (old, _) => { node.size += old.is_none() as usize; return (old, None); }
            },
        };
        if node.items.len() < Self::MOST {
            node.size += 1;
            node.put(i, entry, kid);
            return (None, None);
        }
        // Keys that come in order leave full nodes behind.
        let at = if i == Self::MOST { i - 1 } else { Self::MOST / 2 };
        let items = node.items.split_off(at + 1);
        let kids = if kid.is_some() { node.kids.split_off(at + 1) } else { vec![] };
        let middle = node.items.pop().unwrap();
        let mut right = MapNode { size: 0, items, kids };
        if i <= at { node.put(i, entry, kid); } else { right.put(i - at - 1, entry, kid); }
        let right = MapNode::new(right.items, right.kids);
        node.size -= right.size;
        (None, Some((middle, right)))
    }

    fn put(&mut self, i: usize, entry: Entry, kid: Option<Rc<Self>>) {
        fn put<T>(v: &mut Vec<T>, i: usize, x: T, most: usize) {
            if v.len() == v.capacity() { v.reserve_exact((v.len() / 2 + 1).min(most.saturating_sub(v.len()).max(1))); }
            v.insert(i, x);
        }
        put(&mut self.items, i, entry, Self::MOST);
        if let Some(kid) = kid { put(&mut self.kids, i + 1, kid, Self::MOST + 1); }
    }

    /// Remove a key that is present.
    fn remove(this: &mut Rc<Self>, key: &OrdTerm) -> Term {
        let node = Rc::make_mut(this);
        node.size -= 1;
        let (i, value) = match node.find(key) {
            Ok(i) if node.kids.is_empty() => return node.items.remove(i).1,
            Ok(i) => { let last = Self::pop(&mut node.kids[i]); (i, std::mem::replace(&mut node.items[i], last).1) }
            Err(i) => (i, Self::remove(&mut node.kids[i], key)),
        };
        node.fill(i);
        value
    }

    /// Remove the last entry.
    fn pop(this: &mut Rc<Self>) -> Entry {
        let node = Rc::make_mut(this);
        node.size -= 1;
        if node.kids.is_empty() { return node.items.pop().unwrap(); }
        let i = node.items.len();
        let last = Self::pop(&mut node.kids[i]);
        node.fill(i);
        last
    }

    /// When a subtree has few entries at its top, it joins the one at its side or gets one from it.
    fn fill(&mut self, i: usize) {
        if self.kids[i].items.len() >= Self::LEAST { return; }
        let i = i.saturating_sub(1);
        let n = self.kids[i + 1].items.len();
        if self.kids[i].items.len() + n < Self::MOST {
            let mut right = self.kids.remove(i + 1);
            let left = Rc::make_mut(&mut self.kids[i]);
            left.size += 1 + right.size;
            left.items.reserve_exact(n + 1);
            left.items.push(self.items.remove(i));
            let right = Rc::make_mut(&mut right);
            left.items.append(&mut right.items);
            left.kids.append(&mut right.kids);
            return;
        }
        let [left, right] = &mut self.kids[i..i + 2] else { unreachable!() };
        let (left, right) = (Rc::make_mut(left), Rc::make_mut(right));
        let between = &mut self.items[i];
        let moved = if left.items.len() < n {
            left.items.push(std::mem::replace(between, right.items.remove(0)));
            if right.kids.is_empty() { 1 } else { left.kids.push(right.kids.remove(0)); 1 + left.kids.last().unwrap().size as isize }
        } else {
            right.items.insert(0, std::mem::replace(between, left.items.pop().unwrap()));
            left.kids.pop().map_or(-1, |kid| { right.kids.insert(0, kid); -1 - right.kids[0].size as isize })
        };
        left.size = left.size.wrapping_add_signed(moved);
        right.size = right.size.wrapping_add_signed(-moved);
    }

    /// The tree of the next `n` entries, which come in order. `full` is how many fit in a tree of its depth.
    fn of(n: usize, full: usize, items: &mut impl Iterator<Item = Entry>) -> Rc<Self> {
        if full == Self::MOST { return Self::new(items.take(n).collect(), vec![]); }
        // Each subtree goes with the entry after it.
        let below = full / (Self::MOST + 1);
        let count = (n + 1).div_ceil(below + 1);
        let (mut own, mut kids) = (Vec::with_capacity(count - 1), Vec::with_capacity(count));
        for i in 0..count {
            kids.push(Self::of((n + 1) * (i + 1) / count - (n + 1) * i / count - 1, below, items));
            if i + 1 < count { own.extend(items.next()); }
        }
        Self::new(own, kids)
    }
}

/// The tree of all these entries, more than FEW and in order
fn map_of(items: Vec<Entry>) -> TermMap {
    let mut full = MapNode::MOST;
    while full < items.len() { full = full * (MapNode::MOST + 1) + MapNode::MOST; }
    TermMap::Many(MapNode::of(items.len(), full, &mut items.into_iter()))
}

impl Default for TermMap { fn default() -> Self { TermMap::new() } }
impl Clone for TermMap {
    /// Who makes a copy is about to change it: there is room for one more.
    fn clone(&self) -> Self {
        match self {
            TermMap::Few(v) => TermMap::Few(copy_items(v, 1)),
            TermMap::Many(t) => TermMap::Many(t.clone()),
        }
    }
}

/// Where a key is, or its place.
#[inline]
fn few_find(v: &[Entry], key: &OrdTerm) -> Result<usize, usize> {
    match key.0 {
        // Most keys are atoms, and their order is that of their text: first those that are the same.
        Term::Atom(a) => if let Some(i) = v.iter().position(|e| matches!(e.0.0, Term::Atom(b) if a == b)) { return Ok(i); }
        Term::Int(n) if v.len() <= 8 => if let Some(i) = v.iter().position(|e| matches!(e.0.0, Term::Int(m) if n == m)) { return Ok(i); }
        _ => {}
    }
    v.binary_search_by(|e| e.0.cmp(key))
}

impl TermMap {
    pub fn new() -> Self { TermMap::Few(vec![]) }
    pub fn len(&self) -> usize { match self { TermMap::Few(v) => v.len(), TermMap::Many(t) => t.size } }
    pub fn is_empty(&self) -> bool { self.len() == 0 }
    pub fn get(&self, key: &OrdTerm) -> Option<&Term> {
        let mut node = match self {
            TermMap::Few(v) => return match key.0 {
                Term::Atom(a) => v.iter().find(|e| matches!(e.0.0, Term::Atom(b) if a == b)).map(|e| &e.1),
                _ => few_find(v, key).ok().map(|i| &v[i].1),
            },
            TermMap::Many(t) => t,
        };
        loop {
            match node.find(key) {
                Ok(i) => return Some(&node.items[i].1),
                Err(i) => node = node.kids.get(i)?,
            }
        }
    }
    pub fn contains_key(&self, key: &OrdTerm) -> bool { self.get(key).is_some() }
    /// The value of a key that will soon get another one. It leaves the map if this is its only owner.
    fn take(this: &mut Rc<Self>, key: &OrdTerm) -> Option<Term> {
        fn alone<'a>(mut t: &'a mut Rc<MapNode>, key: &OrdTerm) -> Option<&'a mut Term> {
            loop {
                let node = Rc::get_mut(t)?;
                match node.find(key) {
                    Ok(i) => return Some(&mut node.items[i].1),
                    Err(i) => t = node.kids.get_mut(i)?,
                }
            }
        }
        let own = Rc::get_mut(this).and_then(|m| match m { TermMap::Few(v) => few_find(v, key).ok().map(|i| &mut v[i].1), TermMap::Many(t) => alone(t, key) });
        if let Some(v) = own { return Some(std::mem::replace(v, Term::Nil)); }
        this.get(key).cloned()
    }
    pub fn insert(&mut self, key: OrdTerm, value: Term) -> Option<Term> {
        match self {
            TermMap::Many(t) => {
                let (old, more) = MapNode::insert(t, key, value);
                if let Some((middle, right)) = more { *t = MapNode::new(vec![middle], vec![t.clone(), right]); }
                return old;
            }
            TermMap::Few(v) => match few_find(v, &key) {
                Ok(i) => return Some(std::mem::replace(&mut v[i].1, value)),
                Err(i) => {
                    v.insert(i, (key, value));
                    if v.len() > FEW { *self = map_of(std::mem::take(v)); }
                }
            }
        }
        None
    }
    pub fn remove(&mut self, key: &OrdTerm) -> Option<Term> {
        match self {
            TermMap::Few(v) => few_find(v, key).ok().map(|i| v.remove(i).1),
            TermMap::Many(_) if !self.contains_key(key) => None,
            TermMap::Many(t) => {
                let old = MapNode::remove(t, key);
                if t.items.is_empty() { *t = t.kids[0].clone(); }
                // Not at the limit itself, for a map that goes over it and back.
                if t.size <= FEW / 2 { *self = TermMap::Few(self.iter().map(|(k, v)| (k.clone(), v.clone())).collect()); }
                Some(old)
            }
        }
    }
    pub fn iter(&self) -> MapIter<'_> { self.iter_from(0) }
    /// Without the first `skip` entries.
    pub fn iter_from(&self, mut skip: usize) -> MapIter<'_> {
        let left = self.len().saturating_sub(skip);
        let mut node = match self {
            TermMap::Few(v) => return MapIter { few: v[v.len() - left..].iter(), nodes: vec![], left },
            TermMap::Many(t) => t,
        };
        let mut nodes = vec![];
        'down: while !node.kids.is_empty() {
            for (i, kid) in node.kids.iter().enumerate() {
                if skip <= kid.size {
                    if i < node.items.len() { nodes.push((&**node, i)); }
                    node = kid;
                    continue 'down;
                }
                skip -= kid.size + 1;
            }
            return MapIter { few: [].iter(), nodes: vec![], left };
        }
        MapIter { few: node.items[skip.min(node.items.len())..].iter(), nodes, left }
    }
    pub fn keys(&self) -> impl Iterator<Item = &OrdTerm> { self.iter().map(|e| e.0) }
    pub fn values(&self) -> impl Iterator<Item = &Term> { self.iter().map(|e| e.1) }
}

/// The entries of a leaf still to visit, and then those of the nodes above from the one at an index. And how many are left.
pub struct MapIter<'a> { few: std::slice::Iter<'a, Entry>, nodes: Vec<(&'a MapNode, usize)>, left: usize }
impl<'a> Iterator for MapIter<'a> {
    type Item = (&'a OrdTerm, &'a Term);
    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        self.left = self.left.saturating_sub(1);
        if let Some((k, v)) = self.few.next() { return Some((k, v)); }
        let (node, i) = self.nodes.pop()?;
        if i + 1 < node.items.len() { self.nodes.push((node, i + 1)); }
        let mut below = &node.kids[i + 1];
        while !below.kids.is_empty() { self.nodes.push((below, 0)); below = &below.kids[0]; }
        self.few = below.items.iter();
        let (k, v) = &node.items[i];
        Some((k, v))
    }
    fn size_hint(&self) -> (usize, Option<usize>) { (self.left, Some(self.left)) }
}
impl<'a> IntoIterator for &'a TermMap {
    type Item = (&'a OrdTerm, &'a Term);
    type IntoIter = MapIter<'a>;
    fn into_iter(self) -> MapIter<'a> { self.iter() }
}
impl FromIterator<(OrdTerm, Term)> for TermMap {
    /// The last one with the same key stays. In order they need no search and no balancing.
    fn from_iter<I: IntoIterator<Item = (OrdTerm, Term)>>(items: I) -> Self {
        let mut rest = items.into_iter();
        let mut first: Vec<_> = rest.by_ref().take(1 << 16).collect();
        if !first.is_sorted_by(|a, b| a.0 < b.0) {
            first.sort_by(|a, b| a.0.cmp(&b.0));
            first.reverse();
            first.dedup_by(|a, b| a.0 == b.0);
            first.reverse();
        }
        let mut map = if first.len() <= FEW { first.shrink_to_fit(); TermMap::Few(first) } else { map_of(first) };
        for (k, v) in rest { map.insert(k, v); }
        map
    }
}

impl Term {
    pub fn from_bigint(b: BigInt) -> Term {
        match b.to_i128().and_then(|v| i64::try_from(v).ok()) {
            Some(v) => Term::Int(v),
            None => Term::BigInt(Rc::new(b)),
        }
    }

    /// An integer of any size.
    #[inline]
    pub fn int(v: i128) -> Term {
        match i64::try_from(v) {
            Ok(v) => Term::Int(v),
            Err(_) => Term::BigInt(Rc::new(BigInt::from_i128(v))),
        }
    }

    /// The value of an integer below 2^127.
    pub fn as_i128(&self) -> Option<i128> {
        match self { Term::Int(v) => Some(*v as i128), Term::BigInt(b) => b.to_i128(), _ => None }
    }

    pub fn as_bigint(&self) -> Option<BigInt> {
        match self {
            Term::Int(v) => Some(BigInt::from_i128(*v as i128)),
            Term::BigInt(b) => Some((**b).clone()),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Term::Int(v) => Some(*v as f64),
            Term::BigInt(b) => Some(b.to_f64()),
            Term::Float(f) => Some(*f),
            _ => None,
        }
    }

    /// The number of a reference.
    pub fn ref_id(&self) -> Option<u64> {
        match self { Term::Ref(id) => Some(*id), Term::Handle(h) => Some(h.id), _ => None }
    }

    pub fn type_rank(&self) -> u8 {
        // Canonical Erlang term order:
        // number < atom < ref < fun < port < pid < tuple < map < nil < list < bitstring < native_record
        match self {
            Term::Int(_) | Term::BigInt(_) | Term::Float(_) => 0,
            Term::Atom(_) => 1,
            Term::Ref(_) | Term::Handle(_) => 2,
            Term::Fun(_) => 3,
            Term::Port(_) => 4,
            Term::Pid(_) => 5,
            Term::Tuple(_) => 6,
            Term::Map(_) => 7,
            Term::Nil => 8,
            Term::Cons(_) => 9,
            Term::Bin(_) => 10,
            Term::NativeRec(_) => 11,
            Term::CatchTag { .. } | Term::MatchCtx(_) => 12,
        }
    }

    pub fn is_integer(&self) -> bool { matches!(self, Term::Int(_) | Term::BigInt(_)) }
    pub fn is_number(&self) -> bool { matches!(self, Term::Int(_) | Term::BigInt(_) | Term::Float(_)) }

    #[inline(always)]
    pub fn cons(h: Term, t: Term) -> Term { Term::Cons(list::cons(h.into_raw(), t.into_raw())) }
    pub fn tuple(v: Vec<Term>) -> Term { Term::Tuple(v.into()) }
    pub fn list(items: Vec<Term>) -> Term { list::build(items, Term::Nil) }
    /// A list of these elements and then `tail`.
    pub fn list_with(items: Vec<Term>, tail: Term) -> Term { list::build(items, tail) }
    /// A list of integers from 0 to 255 and then `tail`.
    pub fn text(bytes: &[u8], tail: Term) -> Term { list::text(bytes, tail) }
    pub fn string(s: &str) -> Term {
        if s.is_ascii() { Term::text(s.as_bytes(), Term::Nil) } else { Term::list(s.chars().map(|c| Term::Int(c as i64)).collect()) }
    }

    /// The elements of a list. None if this is not one.
    pub fn cells(&self) -> list::Cells<'_> { list::Cells::new(self) }
    pub fn is_list(&self) -> bool { matches!(self, Term::Nil | Term::Cons(_)) }

    /// The bits of the term, which goes on being the owner of what they refer to.
    #[inline(always)]
    fn shallow(&self) -> std::mem::ManuallyDrop<Term> {
        // SAFETY: the copy is never dropped.
        unsafe { std::ptr::read(self as *const Term as *const std::mem::ManuallyDrop<Term>) }
    }

    pub fn to_vec(&self) -> Option<Vec<Term>> {
        let mut out = Vec::with_capacity(list::length(self)?);
        out.extend(self.cells().map(|x| (*x).clone()));
        Some(out)
    }

    pub fn to_string_lossy(&self) -> Option<String> {
        list::length(self)?;
        self.cells().map(|x| match *x { Term::Int(c) => char::from_u32(c as u32), _ => None }).collect()
    }
}

thread_local! {
    /// The names of the atom table of this thread, to compare terms without it at hand.
    static ATOM_NAMES: std::cell::Cell<*const (u64, &'static str)> = const { std::cell::Cell::new(std::ptr::null()) };
}

pub fn cmp_atoms(a: AtomId, b: AtomId) -> Ordering {
    if a == b { return Ordering::Equal; }
    // SAFETY: atoms only come from the table, which sets this whenever it grows and lives as long as the VM.
    let (a, b) = unsafe { let names = ATOM_NAMES.get(); (&*names.add(a as usize), &*names.add(b as usize)) };
    a.0.cmp(&b.0).then_with(|| a.1.cmp(b.1))
}

/// The first bytes of the name of an atom, as a number.
pub fn atom_order(a: AtomId) -> u64 {
    // SAFETY: as above.
    unsafe { (*ATOM_NAMES.get().add(a as usize)).0 }
}

pub fn cmp_numbers(a: &Term, b: &Term) -> Ordering {
    match (a, b) {
        (Term::Int(x), Term::Int(y)) => x.cmp(y),
        (Term::Int(x), Term::BigInt(y)) => BigInt::from_i128(*x as i128).cmp(y),
        (Term::BigInt(x), Term::Int(y)) => (**x).cmp(&BigInt::from_i128(*y as i128)),
        (Term::BigInt(x), Term::BigInt(y)) => x.cmp(y),
        (Term::Float(x), Term::Float(y)) => {
            if *x == *y { Ordering::Equal } else if *x < *y { Ordering::Less } else { Ordering::Greater }
        }
        (Term::Float(f), int_t) | (int_t, Term::Float(f)) => {
            let is_a_float = matches!(a, Term::Float(_));
            let ord = cmp_float_int(*f, int_t);
            if is_a_float { ord } else { ord.reverse() }
        }
        _ => Ordering::Equal,
    }
}

fn cmp_float_int(f: f64, int_t: &Term) -> Ordering {
    if f.is_nan() { return Ordering::Greater; }
    let bi = int_t.as_bigint().unwrap();
    if f.is_infinite() {
        return if f.is_sign_positive() { Ordering::Greater } else { Ordering::Less };
    }
    if f == 0.0 {
        return if bi.is_zero() { Ordering::Equal } else if bi.neg { Ordering::Greater } else { Ordering::Less };
    }
    let f_neg = f < 0.0;
    if f_neg && !bi.neg { return Ordering::Less; }
    if !f_neg && bi.neg { return Ordering::Greater; }
    // Compare exact value: decompose f = m * 2^e
    let bits = f.abs().to_bits();
    let exp_bits = ((bits >> 52) & 0x7FF) as i32;
    let frac = bits & ((1u64 << 52) - 1);
    let (mant, exp) = if exp_bits == 0 {
        (frac, -1022 - 52)
    } else {
        ((1u64 << 52) | frac, exp_bits - 1023 - 52)
    };
    let mag_ord = if exp >= 0 {
        let f_bi = BigInt::from_u128(false, mant as u128).shl(exp as usize);
        f_bi.cmp(&bi.abs())
    } else {
        let shift = (-exp) as usize;
        let lhs = BigInt::from_u128(false, mant as u128);
        let rhs = bi.abs().shl(shift);
        lhs.cmp(&rhs)
    };
    if f_neg { mag_ord.reverse() } else { mag_ord }
}

/// The same as `term_cmp`, with what is most common here: small integers, atoms and tuples of them.
#[inline(always)]
fn cmp_parts(a: &Term, b: &Term, exact: bool) -> Ordering {
    match (a, b) {
        (Term::Int(a), Term::Int(b)) => a.cmp(b),
        (Term::Atom(a), Term::Atom(b)) => cmp_atoms(*a, *b),
        (Term::Tuple(a), Term::Tuple(b)) => cmp_tuples(a, b, exact),
        _ => term_cmp(a, b, exact),
    }
}

fn cmp_tuples(a: &Tuple, b: &Tuple, exact: bool) -> Ordering {
    if a.len() != b.len() { return a.len().cmp(&b.len()); }
    if a.0 == b.0 { return Ordering::Equal; }
    for (a, b) in a.iter().zip(b.iter()) {
        let c = cmp_parts(a, b, exact);
        if c != Ordering::Equal { return c; }
    }
    Ordering::Equal
}

pub fn term_cmp(a: &Term, b: &Term, exact: bool) -> Ordering {
    let ra = a.type_rank();
    let rb = b.type_rank();
    if ra != rb { return ra.cmp(&rb); }
    if a.is(b) { return Ordering::Equal; }
    match (a, b) {
        (x, y) if x.is_number() && y.is_number() => {
            let c = cmp_numbers(x, y);
            if c != Ordering::Equal || !exact {
                c
            } else {
                // In exact map key order: int < float, and -0.0 vs +0.0 distinguished by sign bit
                match (x, y) {
                    (Term::Float(fx), Term::Float(fy)) => {
                        if *fx == 0.0 && *fy == 0.0 {
                            fy.is_sign_negative().cmp(&fx.is_sign_negative())
                        } else {
                            Ordering::Equal
                        }
                    }
                    (Term::Float(_), _) => Ordering::Greater,
                    (_, Term::Float(_)) => Ordering::Less,
                    _ => Ordering::Equal,
                }
            }
        }
        (Term::Atom(x), Term::Atom(y)) => {
            cmp_atoms(*x, *y)
        }
        (Term::Ref(_) | Term::Handle(_), Term::Ref(_) | Term::Handle(_)) => dist::cmp_refs(a, b),
        (Term::Port(x), Term::Port(y)) | (Term::Pid(x), Term::Pid(y)) => dist::cmp_ids(*x, *y),
        (Term::Nil, Term::Nil) => Ordering::Equal,
        (Term::Cons(x), Term::Cons(y)) => {
            if x.is(y) { return Ordering::Equal; }
            let (mut x, mut y) = (a.cells(), b.cells());
            while let (Term::Cons(_), Term::Cons(_)) = (x.rest(), y.rest()) {
                let (Some(h), Some(k)) = (x.next(), y.next()) else { unreachable!() };
                let c = cmp_parts(&h, &k, exact);
                if c != Ordering::Equal { return c; }
            }
            term_cmp(x.rest(), y.rest(), exact)
        }
        (Term::Tuple(x), Term::Tuple(y)) => cmp_tuples(x, y, exact),
        (Term::Map(x), Term::Map(y)) => {
            if x.len() != y.len() { return x.len().cmp(&y.len()); }
            for ((kx, _), (ky, _)) in x.iter().zip(y.iter()) {
                let c = term_cmp(&kx.0, &ky.0, exact);
                if c != Ordering::Equal { return c; }
            }
            for ((_, vx), (_, vy)) in x.iter().zip(y.iter()) {
                let c = term_cmp(vx, vy, exact);
                if c != Ordering::Equal { return c; }
            }
            Ordering::Equal
        }
        (Term::Bin(x), Term::Bin(y)) => x.cmp_bits(y),
        (Term::NativeRec(x), Term::NativeRec(y)) => {
            let c = cmp_atoms(x.module, y.module);
            if c != Ordering::Equal { return c; }
            let c2 = cmp_atoms(x.name, y.name);
            if c2 != Ordering::Equal { return c2; }
            if x.fields.len() != y.fields.len() { return x.fields.len().cmp(&y.fields.len()); }
            for ((kx, vx), (ky, vy)) in x.fields.iter().zip(y.fields.iter()) {
                let ck = cmp_atoms(*kx, *ky);
                if ck != Ordering::Equal { return ck; }
                let cv = term_cmp(vx, vy, exact);
                if cv != Ordering::Equal { return cv; }
            }
            Ordering::Equal
        }
        (Term::Fun(x), Term::Fun(y)) => {
            fn parts(f: &FunVal) -> (bool, AtomId, usize, &[Term]) {
                match f {
                    FunVal::Local { module, entry_label, env, .. } => (false, *module, *entry_label, env),
                    FunVal::Unknown { module, index, env, .. } => (false, *module, *index, env),
                    FunVal::Export { module, func, .. } => (true, *module, *func as usize, &[]),
                }
            }
            let ((ex, mx, fx, vx), (ey, my, fy, vy)) = (parts(x), parts(y));
            let code = |f: &FunVal| match f { FunVal::Local { code, .. } => *code, FunVal::Unknown { .. } => usize::MAX, FunVal::Export { arity, .. } => *arity };
            ex.cmp(&ey).then_with(|| cmp_atoms(mx, my)).then_with(|| if ex { cmp_atoms(fx as AtomId, fy as AtomId) } else { fx.cmp(&fy) })
                .then_with(|| code(x).cmp(&code(y))).then(vx.len().cmp(&vy.len()))
                .then_with(|| vx.iter().zip(vy).map(|(x, y)| term_cmp(x, y, exact)).find(|c| c.is_ne()).unwrap_or(Ordering::Equal))
        }
        _ => Ordering::Equal,
    }
}

pub fn term_eq_exact(a: &Term, b: &Term) -> bool {
    if a.is(b) { return true; }
    match (a, b) {
        (Term::Int(x), Term::Int(y)) => x == y,
        (Term::BigInt(x), Term::BigInt(y)) => x == y,
        (Term::Int(x), Term::BigInt(y)) => BigInt::from_i128(*x as i128) == **y,
        (Term::BigInt(x), Term::Int(y)) => **x == BigInt::from_i128(*y as i128),
        (Term::Float(x), Term::Float(y)) => x.to_bits() == y.to_bits(),
        (Term::Atom(x), Term::Atom(y)) => x == y,
        (Term::Nil, Term::Nil) => true,
        (Term::Pid(x), Term::Pid(y)) => x == y,
        (Term::Port(x), Term::Port(y)) => x == y,
        (Term::Ref(x), Term::Ref(y)) => x == y,
        (Term::Ref(_) | Term::Handle(_), Term::Ref(_) | Term::Handle(_)) => a.ref_id() == b.ref_id(),
        (Term::Cons(x), Term::Cons(y)) => {
            if x.is(y) { return true; }
            let (mut x, mut y) = (a.cells(), b.cells());
            while let (Term::Cons(_), Term::Cons(_)) = (x.rest(), y.rest()) {
                let (Some(h), Some(k)) = (x.next(), y.next()) else { unreachable!() };
                if !term_eq_exact(&h, &k) { return false; }
            }
            term_eq_exact(x.rest(), y.rest())
        }
        (Term::Tuple(x), Term::Tuple(y)) => {
            x.len() == y.len() && x.iter().zip(y.iter()).all(|(a, b)| term_eq_exact(a, b))
        }
        (Term::Bin(x), Term::Bin(y)) => x.bit_len() == y.bit_len() && x.cmp_bits(y) == Ordering::Equal,
        (Term::Map(x), Term::Map(y)) => {
            x.len() == y.len()
                && x.iter().zip(y.iter()).all(|((kx, vx), (ky, vy))| {
                    term_eq_exact(&kx.0, &ky.0) && term_eq_exact(vx, vy)
                })
        }
        (Term::NativeRec(x), Term::NativeRec(y)) => {
            x.module == y.module && x.name == y.name && x.fields.len() == y.fields.len()
                && x.fields.iter().zip(y.fields.iter()).all(|((kx, vx), (ky, vy))| {
                    kx == ky && term_eq_exact(vx, vy)
                })
        }
        (Term::Fun(x), Term::Fun(y)) => match (&**x, &**y) {
            (
                FunVal::Local { module: m1, code: c1, entry_label: l1, arity: a1, env: e1 },
                FunVal::Local { module: m2, code: c2, entry_label: l2, arity: a2, env: e2 },
            ) => m1 == m2 && c1 == c2 && l1 == l2 && a1 == a2 && e1.len() == e2.len()
                && e1.iter().zip(e2.iter()).all(|(a, b)| term_eq_exact(a, b)),
            (
                FunVal::Export { module: m1, func: f1, arity: a1 },
                FunVal::Export { module: m2, func: f2, arity: a2 },
            ) => m1 == m2 && f1 == f2 && a1 == a2,
            (
                FunVal::Unknown { module: m1, index: i1, md5: d1, env: e1, .. },
                FunVal::Unknown { module: m2, index: i2, md5: d2, env: e2, .. },
            ) => m1 == m2 && i1 == i2 && d1 == d2 && e1.len() == e2.len()
                && e1.iter().zip(e2.iter()).all(|(a, b)| term_eq_exact(a, b)),
            _ => false,
        },
        _ => false,
    }
}

pub fn term_eq_arith(a: &Term, b: &Term) -> bool {
    term_cmp(a, b, false) == Ordering::Equal
}

impl PartialEq for OrdTerm {
    fn eq(&self, other: &Self) -> bool { term_eq_exact(&self.0, &other.0) }
}
impl Eq for OrdTerm {}
impl PartialOrd for OrdTerm {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) }
}
impl Ord for OrdTerm {
    #[inline]
    fn cmp(&self, other: &Self) -> Ordering {
        cmp_parts(&self.0, &other.0, true)
    }
}

// ============================================================================
// 3. BEAM Bytecode & Module Representation
// ============================================================================

#[derive(Clone, Debug)]
pub enum Arg {
    U(usize),
    I(i64),
    /// An integer that does not fit in `I`.
    BigI(Rc<BigInt>),
    A(AtomId), // 0 means Nil
    X(usize),
    Y(usize),
    F(usize),
    Lit(usize),
    List(Box<Vec<Arg>>),
    Alloc,
}

#[derive(Clone, Debug)]
pub struct Instr {
    pub op: u8,
    pub args: Box<[Arg]>,
}

#[derive(Clone, Debug)]
pub struct FunEntry {
    pub func: AtomId,
    pub arity: usize,
    pub label: usize,
    pub index: usize,
    pub num_free: usize,
    pub uniq: u32,
}

/// Whether a call returns to its caller, and what it deallocates when it does not.
#[derive(Clone, Copy, PartialEq)]
enum Tail { No, Only, Last(usize) }

/// What deactivates an alias, besides unalias/1.
#[derive(Clone, Copy, PartialEq)]
pub enum AliasMode { Explicit, Demonitor, ReplyDemonitor, Reply }

pub struct Monitor {
    pub reference: u64,
    pub watcher: u64,
    /// First element of the message, normally 'DOWN'.
    pub tag: Term,
    /// The pid, or {Name, Node} when monitored by name.
    pub object: Term,
}

#[derive(Clone, Debug)]
pub struct NativeRecDef {
    pub name: AtomId,
    pub exported: bool,
    pub fields: Vec<(AtomId, Option<Term>)>,
}

/// Modules whose C NIF library has a Rust implementation.
const NIF_LIBS: &[(&str, &[(&str, usize)], fn(&mut Vm, u64, usize, &[Term]) -> Result<Term, Exc>)] = &[
    ("crypto", crypto_nif::STUBS, |vm, _, i, args| crypto_nif::call(vm, i, args)),
    ("prim_tty", tty_nif::STUBS, tty_nif::call),
    ("prim_file", file_nif::STUBS, file_nif::call),
    ("zlib", zlib_nif::STUBS, zlib_nif::call),
    ("zstd", zstd_nif::STUBS, zstd_nif::call),
    ("prim_socket", socket_nif::STUBS, socket_nif::call),
    ("prim_buffer", file_nif::BUFFER_STUBS, file_nif::buffer),
    ("asn1rt_nif", kylix_bif::ASN1_STUBS, kylix_bif::asn1_nif),
];

/// Internal instruction: call the native implementation of a NIF and return.
const OP_NIF: u8 = 254;
/// Internal instruction: the same for a BIF that kylix_bif::try_bif implements.
const OP_BIF: u8 = 253;

/// Prefix of the name under which the original of a replaced function is called.
pub const INHERITED: &str = "inherited ";

/// What a module with `-helper(Module)` does to one function of that module.
#[derive(Clone)]
pub struct Helper {
    pub by: AtomId,
    /// Replace an existing function instead of adding one.
    pub replace: bool,
    /// The -vsn of the module it was made for.
    version: Option<Term>,
    pub state: HelperState,
}

/// Waiting for the module to be loaded, in use, or why not.
#[derive(Clone, Copy, PartialEq)]
pub enum HelperState { Waiting, Active, Ignored(&'static str) }

/// The function that is wrong, if it is one, and why.
pub type HelperError = (Option<(AtomId, AtomId, usize)>, &'static str);

struct HelperSpec { target: AtomId, version: Option<Term>, replace: Vec<(AtomId, usize)>, functions: Vec<(AtomId, usize)> }

fn flatten(t: &Term, out: &mut Vec<Term>) {
    match t.to_vec() { Some(items) => items.iter().for_each(|i| flatten(i, out)), None => out.push(t.clone()) }
}

pub struct BeamModule {
    pub name: AtomId,
    pub atoms: Vec<AtomId>, // 1-indexed in BEAM; atoms[0] is dummy
    pub imports: Vec<(AtomId, AtomId, usize)>,
    pub exports: IdMap<(AtomId, usize), usize>, // (func, arity) -> label
    pub locals: IdMap<(AtomId, usize), usize>,
    pub lambdas: Vec<FunEntry>,
    pub literals: Vec<Term>,
    pub strings: Vec<u8>,
    /// The Code, LitT and Line chunks. Most modules of a release are loaded and never called, and
    /// most functions of the others too: each one is decoded when it is called the first time.
    packed: [Box<[u8]>; 3],
    pub on_load: bool,
    /// What was decoded, in the order it was. Addresses (pc) count the instructions of all of it.
    pub code: Vec<Piece>,
    pub compact: Option<Box<Compact>>,
    /// label -> pc, or LATER and the index of its function. Empty until something runs in the module.
    labels: Vec<u32>,
    functions: Vec<Function>,
    /// Lines and files of the Line chunk, decoded for the first stack trace.
    lines: std::cell::OnceCell<(Vec<(u32, u32)>, Vec<String>)>,
    pub attrs: Term,
    pub compile_info: Term,
    pub md5: Vec<u8>,
    pub native_records: HashMap<AtomId, NativeRecDef>,
}

/// A function in the Code chunk, where it begins at the byte `at`; `entry` is the label to call.
#[derive(Clone, Copy)]
struct Function { name: AtomId, arity: u32, at: u32, entry: u32 }

/// The instructions of a function, from the label before its func_info, and one more to end them.
/// Once translated to operations they are dropped, and decoded again if `step_proc` or a stack
/// trace needs them. Not the `fixed` ones, that differ from the Code chunk.
pub struct Piece { start: u32, len: u32, function: u32, fixed: bool, code: std::cell::OnceCell<Rc<[Instr]>> }

/// Of a label whose function was not decoded.
const LATER: u32 = 1 << 31;

impl BeamModule {
    /// Whether it was purged.
    pub fn gone(&self) -> bool { self.packed[0].is_empty() }

    /// About what it takes, in bytes.
    pub fn memory(&self) -> usize {
        use std::mem::{size_of, size_of_val};
        let decoded: usize = self.code.iter().map(|p| size_of::<Piece>() + p.code.get().map_or(0, |c| size_of_val(&**c))).sum();
        size_of::<Self>() + self.packed.iter().map(|b| b.len()).sum::<usize>() + decoded + self.compact.as_ref().map_or(0, |c| c.memory())
            + self.strings.len() + size_of_val(&self.atoms[..]) + size_of_val(&self.imports[..]) + size_of_val(&self.labels[..]) + size_of_val(&self.functions[..])
            + size_of_val(&self.lambdas[..]) + size_of_val(&self.literals[..]) + (self.exports.len() + self.locals.len()) * size_of::<((AtomId, usize), usize)>()
    }

    /// Find the functions, when something first runs in the module. `load_beam_bytes` checked the code.
    fn prepare(&mut self, atoms: &mut AtomTable) {
        self.literals = decode_literals(&std::mem::take(&mut self.packed[1]), atoms).unwrap();
        self.labels = vec![0; read_u32_be(&self.packed[0], 12) as usize + 2];
        let (labels, functions, names) = (&mut self.labels, &mut self.functions, &self.atoms);
        let mut last = (0, 0);
        decode_code(&self.packed[0], None, |at, op, args| {
            match (op, &args[..]) {
                (1, [Arg::U(label)]) => {
                    if *label >= labels.len() { labels.resize(label + 1, 0); }
                    labels[*label] = LATER | functions.len().saturating_sub(1) as u32;
                    if let Some(f @ Function { entry: 0, .. }) = functions.last_mut() { f.entry = *label as u32; }
                    last = (*label, at);
                }
                (2, [_, Arg::A(f), Arg::U(arity)]) => {
                    labels[last.0] = LATER | functions.len() as u32;
                    functions.push(Function { name: names[*f as usize], arity: *arity as u32, at: last.1 as u32, entry: 0 });
                }
                _ => {}
            }
        }).unwrap();
        labels.shrink_to_fit();
        functions.shrink_to_fit();
    }

    fn end(&self) -> u32 { self.code.last().map_or(0, |p| p.start + p.len) }

    /// Where a function is in the Code chunk.
    fn range(&self, function: usize) -> (usize, usize) {
        (self.functions[function].at as usize, self.functions.get(function + 1).map_or(usize::MAX, |f| f.at as usize))
    }


    fn decode(&mut self, function: usize, atoms: &AtomTable) {
        let start = self.end();
        let (Function { name, arity, .. }, range) = (self.functions[function], self.range(function));
        let mut code = vec![];
        let labels = &mut self.labels;
        decode_code(&self.packed[0], Some(range), |_, op, args| {
            if let (1, [Arg::U(label)]) = (op, &args[..]) { labels[*label] = start + code.len() as u32; }
            code.push(Instr { op, args: args.into() });
        }).unwrap();
        // After func_info M F A and its label, the body: here goes what is not in Erlang.
        let body = code.iter().position(|i| i.op == 2).unwrap() + 2;
        let (module, text) = (atoms.get(self.name), atoms.get(name));
        // Replacing the stubs of NIFs is what erlang:load_nif/2 does in ERTS.
        let nif = NIF_LIBS.iter().position(|l| l.0 == module)
            .and_then(|lib| Some((lib, NIF_LIBS[lib].1.iter().position(|(n, a)| *n == text && *a == arity as usize)?)));
        // And the body of a BIF of `erlang` is an error: this is for who gets there with no call, as spawn/3.
        let stub = module == "erlang" && code.iter().any(|i| matches!((i.op, i.args.get(1)), (7 | 8 | 78, Some(Arg::U(n))) if atoms.get(self.imports[*n].1) == "nif_error"));
        let native = if stub || kylix_bif::otp_native::is_native(module, text, arity as usize) {
            self.imports.push((self.name, name, arity as usize));
            Some(Instr { op: OP_BIF, args: [Arg::U(self.imports.len() - 1)].into() })
        } else { nif.map(|(lib, i)| Instr { op: OP_NIF, args: [Arg::U(lib), Arg::U(i), Arg::U(arity as usize)].into() }) };
        if let (Some(native), Some(Instr { op: 1, .. })) = (native, code.get(body - 1)) {
            code.truncate(body);
            code.push(native);
            return self.add(function, code, true);
        }
        self.add(function, code, false);
    }

    fn add(&mut self, function: usize, mut code: Vec<Instr>, fixed: bool) {
        code.push(Instr { op: 3, args: [].into() });
        self.code.push(Piece { start: self.end(), len: code.len() as u32, function: function as u32, fixed, code: Rc::<[Instr]>::from(code).into() });
    }

    fn instructions<'a>(&self, piece: &'a Piece) -> &'a Rc<[Instr]> {
        piece.code.get_or_init(|| {
            let mut code = Vec::with_capacity(piece.len as usize);
            decode_code(&self.packed[0], Some(self.range(piece.function as usize)), |_, op, args| code.push(Instr { op, args: args.into() })).unwrap();
            code.push(Instr { op: 3, args: [].into() });
            code.into()
        })
    }

    /// The piece that has an address.
    fn piece(&self, pc: usize) -> &Piece { &self.code[self.code.partition_point(|p| p.start as usize <= pc) - 1] }

    fn instr(&self, pc: usize) -> &Instr { let p = self.piece(pc); &self.instructions(p)[pc - p.start as usize] }

    fn find(&self, f: AtomId, arity: usize) -> Option<usize> { self.functions.iter().position(|x| (x.name, x.arity as usize) == (f, arity)) }

    /// Make every call of a function go to the one of the same name in the module `to`, or back to
    /// its own code. That code stays, exported under the name `inherited`. Code is only added, so
    /// processes in the middle of the function go on.
    fn redirect(&mut self, f: AtomId, arity: usize, inherited: AtomId, to: Option<AtomId>, atoms: &AtomTable) {
        let Some(function) = self.find(f, arity) else { return };
        if !self.code.iter().any(|p| p.function as usize == function) { self.decode(function, atoms); }
        let piece = self.code.iter().position(|p| p.function as usize == function).unwrap();
        let mut code = self.instructions(&self.code[piece]).to_vec();
        let info = code.iter().position(|i| i.op == 2).unwrap();
        let Some(&Arg::U(entry)) = code[info + 1].args.first() else { return };
        let labels = &mut self.labels;
        let own = *self.exports.entry((inherited, arity)).or_insert_with(|| {
            fn replace(args: &mut [Arg], from: usize, to: usize) {
                for a in args {
                    match a { Arg::F(l) if *l == from => *l = to, Arg::List(items) => replace(items, from, to), _ => {} }
                }
            }
            labels.push(labels[entry]);
            // A receive loop may go back to the entry, which is not a call.
            for instr in &mut code[info + 2..] {
                if !matches!(instr.op, 4..=6) { replace(&mut instr.args, entry, labels.len() - 1); }
            }
            labels.len() - 1
        });
        let stub = [code[info].clone(), code[info + 1].clone()];
        (self.code[piece].code, self.code[piece].fixed) = (Rc::<[Instr]>::from(code).into(), true);
        self.labels[entry] = match to {
            None => self.labels[own],
            Some(to) => {
                self.imports.push((to, f, arity));
                let jump = Instr { op: 78, args: [Arg::U(arity), Arg::U(self.imports.len() - 1)].into() };
                let entry = self.end() + 1;
                self.add(function, [&stub[..], &[jump]].concat(), true);
                entry
            }
        };
        self.compact = None;
    }
}

// ============================================================================
// 4. BEAM IFF Loader & Operand Decoder (OTP 29 Compatible)
// ============================================================================

fn read_u32_be(b: &[u8], p: usize) -> u32 {
    u32::from_be_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
}

fn read_i32_be(b: &[u8], p: usize) -> i32 {
    i32::from_be_bytes([b[p], b[p + 1], b[p + 2], b[p + 3]])
}

fn decode_compact_arg(data: &[u8], pos: &mut usize) -> Result<Arg, String> {
    if *pos >= data.len() {
        return Err("unexpected EOF in BEAM code".into());
    }
    let b0 = data[*pos];
    *pos += 1;
    let tag = b0 & 0x07;
    if tag == 7 {
        // Extended z-tag
        let sub = (b0 >> 4) as usize;
        return match sub {
            1 => {
                // list
                let len = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U len for list, got {:?}", other)),
                };
                let mut items = Vec::with_capacity(len);
                for _ in 0..len {
                    items.push(decode_compact_arg(data, pos)?);
                }
                Ok(Arg::List(Box::new(items)))
            }
            2 => {
                let r = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U for fr, got {:?}", other)),
                };
                // Nothing stays in the float registers across calls: they are the last of the others.
                if r >= FLOATS { return Err(format!("float register {r}")); }
                Ok(Arg::X(REGISTERS - 1 - r))
            }
            3 => {
                let len = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U len for alloc, got {:?}", other)),
                };
                for _ in 0..2 * len { decode_compact_arg(data, pos)?; }
                Ok(Arg::Alloc)
            }
            4 => {
                let idx = match decode_compact_arg(data, pos)? {
                    Arg::U(n) => n,
                    other => return Err(format!("expected U for literal, got {:?}", other)),
                };
                Ok(Arg::Lit(idx))
            }
            5 => {
                // Typed register #tr{r, type_idx}: return underlying register
                let reg = decode_compact_arg(data, pos)?;
                let _type_idx = decode_compact_arg(data, pos)?;
                Ok(reg)
            }
            _ => Err(format!("unknown BEAM z-tag {}", sub)),
        };
    }

    let (is_big, val_i128, big_opt): (bool, i128, Option<BigInt>) = if (b0 & 0x08) == 0 {
        (false, (b0 >> 4) as i128, None)
    } else if (b0 & 0x10) == 0 {
        let b1 = data[*pos];
        *pos += 1;
        let v = (((b0 & 0xE0) as i128) << 3) | (b1 as i128);
        (false, v, None)
    } else {
        let len_code = (b0 >> 5) & 0x07;
        let nbytes = if len_code < 7 {
            (len_code + 2) as usize
        } else {
            let extra = match decode_compact_arg(data, pos)? {
                Arg::U(n) => n,
                _ => return Err("bad extended int length".into()),
            };
            extra + 9
        };
        let slice = &data[*pos..*pos + nbytes];
        *pos += nbytes;
        if tag == 1 {
            let bi = BigInt::from_be_signed(slice);
            if let Some(v) = bi.to_i128() {
                (false, v, None)
            } else {
                (true, 0, Some(bi))
            }
        } else {
            let bi = BigInt::from_be_unsigned(slice);
            if let Some(v) = bi.to_i128() {
                (false, v, None)
            } else {
                (true, 0, Some(bi))
            }
        }
    };

    Ok(match tag {
        0 => Arg::U(val_i128 as usize),
        1 => match i64::try_from(val_i128) {
            Ok(n) if !is_big => Arg::I(n),
            _ => Arg::BigI(Rc::new(big_opt.unwrap_or_else(|| BigInt::from_i128(val_i128)))),
        },
        2 => Arg::A(val_i128 as u32),
        3 => Arg::X(val_i128 as usize),
        4 => Arg::Y(val_i128 as usize),
        5 => Arg::F(val_i128 as usize),
        6 => Arg::I(val_i128 as i64),
        _ => return Err(format!("unknown tag {}", tag)),
    })
}

fn op_arity(op: u8) -> Result<usize, String> {
    Ok(match op {
        1 => 1,   // label
        2 => 3,   // func_info
        3 => 0,   // int_code_end
        4 => 2,   // call
        5 => 3,   // call_last
        6 => 2,   // call_only
        7 => 2,   // call_ext
        8 => 3,   // call_ext_last
        9 => 2,   // bif0
        10 => 4,  // bif1
        11 => 5,  // bif2
        12 => 2,  // allocate
        13 => 3,  // allocate_heap
        16 => 2,  // test_heap
        18 => 1,  // deallocate
        19 => 0,  // return
        20 => 0,  // send
        21 => 0,  // remove_message
        22 => 0,  // timeout
        23 => 2,  // loop_rec
        24 => 1,  // loop_rec_end
        25 => 1,  // wait
        26 => 2,  // wait_timeout
        39..=44 => 3, // is_lt..is_ne_exact
        45..=57 => 2, // type tests
        58 => 3,  // test_arity
        59 => 3,  // select_val
        60 => 3,  // select_tuple_arity
        61 => 1,  // jump
        62 => 2,  // catch
        63 => 1,  // catch_end
        64 => 2,  // move
        65 => 3,  // get_list
        66 => 3,  // get_tuple_element
        67 => 3,  // set_tuple_element
        69 => 3,  // put_list
        72 => 1,  // badmatch
        73 => 0,  // if_end
        74 => 1,  // case_end
        75 => 1,  // call_fun
        77 => 2,  // is_function
        78 => 2,  // call_ext_only
        96 => 2,  // fmove
        97 => 2,  // fconv
        98..=101 => 4, // fadd..fdiv
        102 => 3, // fnegate
        104 => 2, // try
        105 => 1, // try_end
        106 => 1, // try_case
        107 => 1, // try_case_end
        108 => 2, // raise
        112 => 1, // apply
        113 => 2, // apply_last
        114 => 2, // is_boolean
        115 => 3, // is_function2
        117..=119 => 7, // bs_get_integer2/float2/binary2
        120 => 5, // bs_skip_bits2
        121 => 3, // bs_test_tail2
        124 => 5, // gc_bif1
        125 => 6, // gc_bif2
        129 => 2, // is_bitstr
        131 => 3, // bs_test_unit
        132 => 4, // bs_match_string
        133 => 0, // bs_init_writable
        136 => 2, // trim
        138 => 5, // bs_get_utf8
        139 => 4, // bs_skip_utf8
        140 => 5, // bs_get_utf16
        141 => 4, // bs_skip_utf16
        142 => 5, // bs_get_utf32
        143 => 4, // bs_skip_utf32
        149 => 0, // on_load
        152 => 7, // gc_bif3
        153 => 1, // line
        154 => 5, // put_map_assoc
        155 => 5, // put_map_exact
        156 => 2, // is_map
        157 => 3, // has_map_fields
        158 => 3, // get_map_elements
        159 => 4, // is_tagged_tuple
        160 => 0, // build_stacktrace
        161 => 0, // raw_raise
        162 => 2, // get_hd
        163 => 2, // get_tl
        164 => 2, // put_tuple2
        165 => 3, // bs_get_tail
        166 => 4, // bs_start_match3
        167 => 3, // bs_get_position
        168 => 2, // bs_set_position
        169 => 2, // swap
        170 => 4, // bs_start_match4
        171 => 3, // make_fun3
        172 => 1, // init_yregs
        173 => 2, // recv_marker_bind
        174 => 1, // recv_marker_clear
        175 => 1, // recv_marker_reserve
        176 => 1, // recv_marker_use
        177 => 6, // bs_create_bin
        178 => 3, // call_fun2
        179 => 0, // nif_start
        180 => 1, // badrecord
        181 => 5, // update_record
        182 => 3, // bs_match
        183 => 2, // executable_line
        184 => 4, // debug_line
        185 => 6, // bif3
        186 => 2, // is_any_native_record
        187 => 4, // is_native_record
        188 => 3, // get_record_elements
        189 => 6, // put_record
        190 => 3, // is_record_accessible
        191 => 5, // get_record_field
        _ => return Err(format!("unsupported BEAM opcode {}", op)),
    })
}

fn decode_literals(chunk: &[u8], atoms: &mut AtomTable) -> Result<Vec<Term>, String> {
    if chunk.is_empty() { return Ok(vec![]); }
    let raw;
    let data = if read_u32_be(chunk, 0) == 0 { &chunk[4..] } else { raw = zlib_nif::uncompress(&chunk[4..], usize::MAX)?.0; &raw[..] };
    let mut p = 4;
    (0..read_u32_be(data, 0)).map(|_| {
        let size = read_u32_be(data, p) as usize;
        p += 4 + size;
        Ok(kylix_bif::decode_etf(&data[p - size..p], atoms)?.0)
    }).collect()
}

/// Each instruction with the byte where it begins: all, or those from a byte to another.
fn decode_code(chunk: &[u8], range: Option<(usize, usize)>, mut each: impl FnMut(usize, u8, Vec<Arg>)) -> Result<(), String> {
    if chunk.is_empty() { return Err("missing Code chunk".into()); }
    let (mut p, end) = range.unwrap_or((4 + read_u32_be(chunk, 0) as usize, usize::MAX));
    while p < chunk.len().min(end) {
        let (at, op) = (p, chunk[p]);
        p += 1;
        let mut args: Vec<Arg> = (0..op_arity(op)?).map(|_| decode_compact_arg(chunk, &mut p)).collect::<Result<_, _>>()?;
        // bs_start_match4 has Live before the binary: here it gets the order of bs_start_match3.
        if op == 170 { args.swap(1, 2); }
        each(at, op, args);
        if op == 3 { break; } // int_code_end
    }
    Ok(())
}

/// The Line chunk: (file, line) of each location and the files after file 0, the module itself.
fn decode_lines(l: &[u8]) -> Result<(Vec<(u32, u32)>, Vec<String>), String> {
    let (mut lines, mut files) = (vec![], vec![]);
    if l.is_empty() { return Ok((lines, files)); }
    let (num_lines, num_files) = (read_u32_be(l, 12) as usize, read_u32_be(l, 16) as usize);
    let (mut p, mut file) = (20, 0);
    while lines.len() < num_lines {
        match decode_compact_arg(l, &mut p)? {
            Arg::A(f) => file = f,
            Arg::I(n) => lines.push((file, n as u32)),
            Arg::U(n) => lines.push((file, n as u32)),
            _ => return Err("bad Line chunk".into()),
        }
    }
    for _ in 0..num_files {
        let n = u16::from_be_bytes([l[p], l[p + 1]]) as usize;
        files.push(String::from_utf8_lossy(&l[p + 2..p + 2 + n]).into_owned());
        p += 2 + n;
    }
    Ok((lines, files))
}

pub fn load_beam_bytes(bytes: &[u8], atoms: &mut AtomTable) -> Result<BeamModule, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"FOR1" || &bytes[8..12] != b"BEAM" {
        return Err("invalid BEAM IFF header".into());
    }
    let mut chunks: HashMap<[u8; 4], &[u8]> = HashMap::new();
    let mut pos = 12usize;
    while pos + 8 <= bytes.len() {
        let mut tag = [0u8; 4];
        tag.copy_from_slice(&bytes[pos..pos + 4]);
        let sz = read_u32_be(bytes, pos + 4) as usize;
        let data_start = pos + 8;
        let data_end = data_start + sz;
        if data_end > bytes.len() { return Err("truncated BEAM chunk".into()); }
        chunks.insert(tag, &bytes[data_start..data_end]);
        pos = data_end + ((4 - (sz % 4)) % 4);
    }

    // 1. Atom table (AtU8 or Atom)
    let mut mod_atoms = vec![0u32]; // 1-indexed
    if let Some(at) = chunks.get(b"AtU8").or_else(|| chunks.get(b"Atom")) {
        let count_raw = read_i32_be(at, 0);
        let mut p = 4usize;
        if count_raw < 0 {
            let count = (-count_raw) as usize;
            for _ in 0..count {
                let len = match decode_compact_arg(at, &mut p)? {
                    Arg::U(n) => n,
                    _ => return Err("bad AtU8 varint length".into()),
                };
                let s = std::str::from_utf8(&at[p..p + len]).map_err(|_| "bad utf8 atom")?;
                p += len;
                mod_atoms.push(atoms.intern(s));
            }
        } else {
            let count = count_raw as usize;
            for _ in 0..count {
                let len = at[p] as usize;
                p += 1;
                let s = std::str::from_utf8(&at[p..p + len]).map_err(|_| "bad utf8 atom")?;
                p += len;
                mod_atoms.push(atoms.intern(s));
            }
        }
    } else {
        return Err("missing AtU8 chunk".into());
    }
    let mod_name = mod_atoms[1];

    // 2. Import table (ImpT)
    let mut imports = Vec::new();
    if let Some(imp) = chunks.get(b"ImpT") {
        let n = read_u32_be(imp, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let m = mod_atoms[read_u32_be(imp, o) as usize];
            let f = mod_atoms[read_u32_be(imp, o + 4) as usize];
            let a = read_u32_be(imp, o + 8) as usize;
            imports.push((m, f, a));
        }
    }

    // 3. Export table (ExpT)
    let mut exports = IdMap::default();
    if let Some(exp) = chunks.get(b"ExpT") {
        let n = read_u32_be(exp, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let f = mod_atoms[read_u32_be(exp, o) as usize];
            let a = read_u32_be(exp, o + 4) as usize;
            let l = read_u32_be(exp, o + 8) as usize;
            exports.insert((f, a), l);
        }
    }

    // 4. Local table (LocT)
    let mut locals = IdMap::default();
    if let Some(loc) = chunks.get(b"LocT") {
        let n = read_u32_be(loc, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 12;
            let f = mod_atoms[read_u32_be(loc, o) as usize];
            let a = read_u32_be(loc, o + 4) as usize;
            let l = read_u32_be(loc, o + 8) as usize;
            locals.insert((f, a), l);
        }
    }

    // 5. Fun table (FunT)
    let mut lambdas = Vec::new();
    if let Some(ft) = chunks.get(b"FunT") {
        let n = read_u32_be(ft, 0) as usize;
        for i in 0..n {
            let o = 4 + i * 24;
            let func = mod_atoms[read_u32_be(ft, o) as usize];
            let arity = read_u32_be(ft, o + 4) as usize;
            let label = read_u32_be(ft, o + 8) as usize;
            let index = read_u32_be(ft, o + 12) as usize;
            let num_free = read_u32_be(ft, o + 16) as usize;
            let uniq = read_u32_be(ft, o + 20);
            lambdas.push(FunEntry { func, arity, label, index, num_free, uniq });
        }
    }

    // 6. String table (StrT)
    let strings = chunks.get(b"StrT").map(|s| s.to_vec()).unwrap_or_default();

    // 7. Literals: decoded now to check them and to create their atoms.
    // An instruction takes some 4 bytes or more.
    if chunks.get(b"Code").is_some_and(|c| c.len() > 3 * MOST_CODE) { return Err("too much code".into()); }
    let packed: [Box<[u8]>; 3] = [b"Code", b"LitT", b"Line"].map(|tag| chunks.get(tag).map(|c| c[..].into()).unwrap_or_default());
    let literals = decode_literals(&packed[1], atoms)?;

    // 8. Attr & CInf
    let attrs = if let Some(a) = chunks.get(b"Attr") {
        kylix_bif::decode_etf(a, atoms).map_or(Term::Nil, |t| t.0)
    } else { Term::Nil };
    let compile_info = if let Some(c) = chunks.get(b"CInf") {
        kylix_bif::decode_etf(c, atoms).map_or(Term::Nil, |t| t.0)
    } else { Term::Nil };

    // 9. Native Records (Recs chunk - OTP 29 EEP-79)
    let mut native_records = HashMap::new();
    if let Some(rc) = chunks.get(b"Recs") {
        let _ver = read_u32_be(rc, 0);
        let num_items = read_u32_be(rc, 4) as usize;
        let _num_fields = read_u32_be(rc, 8);
        let mut p = 12usize;
        for _ in 0..num_items {
            let _op = rc[p]; // call_last (5)
            p += 1;
            let name_a = match decode_compact_arg(rc, &mut p)? {
                Arg::A(idx) => mod_atoms[idx as usize],
                _ => return Err("bad Recs name".into()),
            };
            let exp_a = match decode_compact_arg(rc, &mut p)? {
                Arg::A(idx) => mod_atoms[idx as usize],
                _ => return Err("bad Recs exported".into()),
            };
            let exported = atoms.get(exp_a) == "true";
            let items = match decode_compact_arg(rc, &mut p)? {
                Arg::List(v) => v,
                _ => return Err("bad Recs field list".into()),
            };
            let mut fields = Vec::new();
            let mut j = 0;
            while j + 1 < items.len() {
                let fname = match &items[j] {
                    Arg::A(idx) => mod_atoms[*idx as usize],
                    _ => return Err("bad Recs field name".into()),
                };
                let def = match &items[j + 1] {
                    Arg::U(0) => None,
                    Arg::A(0) => Some(Term::Nil),
                    Arg::A(idx) => Some(Term::Atom(mod_atoms[*idx as usize])),
                    Arg::I(n) => Some(Term::Int(*n)),
                    Arg::BigI(b) => Some(Term::BigInt(b.clone())),
                    Arg::Lit(idx) => Some(literals[*idx].clone()),
                    _ => None,
                };
                fields.push((fname, def));
                j += 2;
            }
            native_records.insert(name_a, NativeRecDef { name: name_a, exported, fields });
        }
    }

    // 10. Code: also checked now and decoded when it runs.
    let mut on_load = false;
    decode_code(&packed[0], None, |_, op, _| on_load |= op == 149)?;
    decode_lines(&packed[2])?;
    let md5 = kylix_bif::module_md5(|tag| chunks.get(tag).map(|c| &c[..]));

    Ok(BeamModule {
        name: mod_name,
        atoms: mod_atoms,
        imports,
        exports,
        locals,
        lambdas,
        literals: vec![],
        strings,
        packed,
        on_load,
        code: vec![],
        labels: vec![],
        compact: None,
        functions: vec![],
        lines: Default::default(),
        attrs,
        compile_info,
        md5,
        native_records,
    })
}

// ============================================================================
// 5. Processes, Stack Frames & Virtual Machine State
// ============================================================================

/// Where a call returns to: a module, an instruction and, if it is known, its machine code, in one word. None is 0.
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Return(std::num::NonZeroU64);

/// The instructions that a module can have, and the modules that there can be: 22 and 20 bits. The other 22 are the
/// machine code, from the start of its region.
const MOST_CODE: usize = 1 << 22;
const MOST_MODULES: usize = (1 << 20) - 1;

impl Return {
    #[inline(always)]
    pub fn to(mod_id: usize, pc: usize) -> Option<Return> { std::num::NonZeroU64::new((mod_id as u64 + 1) << 22 | pc as u64).map(Return) }
    #[inline(always)]
    pub fn at(self) -> (usize, usize) { ((self.0.get() >> 22) as usize % (MOST_MODULES + 1) - 1, self.0.get() as usize % MOST_CODE) }
    /// Without the machine code.
    fn plain(self) -> Option<Return> { std::num::NonZeroU64::new(self.0.get() << 22 >> 22).map(Return) }
}

#[derive(Clone, Debug)]
pub struct Frame {
    pub saved_cp: Option<Return>,
    pub base: usize, // previous cur_base into proc.y_stack
    pub size: u32, // previous cur_size
    /// How many more frames are below that differ only in the base, `size` less each time.
    pub again: u32,
}

impl Process {
    /// A new frame. A function that calls itself from one place adds one to a count.
    #[inline(always)]
    fn push_frame(&mut self, size: usize) {
        let (base, old) = (self.cur_base, self.cur_size);
        (self.cur_base, self.cur_size) = (self.y_stack.len(), size);
        if let Some(f) = self.frames.last_mut() {
            if f.base + old == base && f.size as usize == old && f.again < u32::MAX
                && f.saved_cp == self.cp && self.cp.is_some() {
                (f.base, f.again) = (base, f.again + 1);
                self.cp = None;
                return;
            }
        }
        if self.frames.len() == self.frames.capacity() { self.frames.reserve_exact(self.frames.len().max(1)); }
        // SAFETY: there is room for one more, and all of it is written.
        unsafe {
            let f = self.frames.as_mut_ptr().add(self.frames.len());
            (&raw mut (*f).saved_cp).write(self.cp);
            (&raw mut (*f).base).write(base);
            (&raw mut (*f).size).write(old as u32);
            (&raw mut (*f).again).write(0);
            self.frames.set_len(self.frames.len() + 1);
        }
        self.cp = None;
    }

    /// The same, or false if there is no room for another one. Only the machine code uses it.
    #[allow(dead_code)]
    #[inline(always)]
    fn push_frame_here(&mut self, size: usize) -> bool {
        let (base, old) = (self.cur_base, self.cur_size);
        // SAFETY: as in `push_frame`.
        unsafe {
            let n = self.frames.len();
            let last = self.frames.as_mut_ptr().wrapping_add(n).wrapping_sub(1);
            // Most of them end at the first test.
            if n > 0 && (*last).saved_cp == self.cp && (*last).base + old == base && (*last).size as usize == old && (*last).again < u32::MAX
                && self.cp.is_some() {
                ((*last).base, (*last).again) = (base, (*last).again + 1);
            } else {
                if n == self.frames.capacity() { return false; }
                let f = last.wrapping_add(1);
                (&raw mut (*f).saved_cp).write(self.cp);
                (&raw mut (*f).base).write(base);
                (&raw mut (*f).size).write(old as u32);
                (&raw mut (*f).again).write(0);
                self.frames.set_len(n + 1);
            }
        }
        (self.cur_base, self.cur_size) = (self.y_stack.len(), size);
        self.cp = None;
        true
    }

    /// Back to the frame before and its return address, but for the registers of this one.
    #[inline(always)]
    fn pop_frame(&mut self) -> bool {
        let Some(f) = self.frames.last_mut() else { return false };
        self.cp = f.saved_cp;
        (self.cur_base, self.cur_size) = (f.base, f.size as usize);
        if f.again > 0 { (f.base, f.again) = (f.base - f.size as usize, f.again - 1); } else { self.frames.pop(); }
        true
    }
}

#[derive(Clone, Debug)]
pub enum ProcState {
    Runnable,
    Waiting(Option<Instant>),
    Exited(Term),
}

pub struct Process {
    pub pid: u64,
    /// The registers: a full set while the process has live values in them,
    /// only the arguments before its first run and nothing in a receive.
    pub x: Vec<Term>,
    pub y_stack: Vec<Term>,
    pub frames: Vec<Frame>,
    pub cur_base: usize,
    pub cur_size: usize,
    pub mod_id: usize,
    pub pc: usize,
    pub cp: Option<Return>,
    pub mailbox: VecDeque<Term>,
    pub recv_pos: usize,
    /// The last reference it made, and how many messages it had then: none of those has it, so who waits for it starts
    /// after them.
    pub mark: (u64, usize),
    pub recv_deadline: Option<Instant>,
    pub dict: Dict,
    pub state: ProcState,
    pub links: BTreeSet<u64>,
    pub rare: Rare,
    /// Whether it may own tables, ports, files or zlib streams, to be looked for when it exits.
    pub owner: bool,
    /// Whether it is in the run queue.
    queued: bool,
    /// From 0, low, to 3, max; and how many turns it gave to others as low.
    pub priority: u8,
    skipped: u8,
    pub reductions: u64,
    /// Its earliest entry in `Vm::sleepers`.
    alarm: Option<Instant>,
    pub trap_exit: bool,
    pub name: Option<AtomId>,
    pub group_leader: u64,
    pub parent: Option<u64>,
    pub initial_call: (AtomId, AtomId, usize),
}

impl Process {
    /// Take the message `at` out of the mailbox.
    #[inline(always)]
    pub fn accept(&mut self, at: usize) {
        if at < self.mark.1 { self.mark.1 -= 1; }
        if at == 0 { self.mailbox.pop_front(); } else { self.mailbox.remove(at); }
    }
}

/// A process dictionary, sorted by key. Most have a few keys, that take less memory in a vector.
pub enum Dict { Few(Vec<(OrdTerm, Term)>), Many(BTreeMap<OrdTerm, Term>) }

impl Default for Dict { fn default() -> Self { Dict::Few(vec![]) } }

impl Dict {
    const FEW: usize = 32;

    pub fn get(&self, key: &OrdTerm) -> Option<&Term> {
        match self {
            Dict::Few(v) => v.binary_search_by(|(k, _)| k.cmp(key)).ok().map(|i| &v[i].1),
            Dict::Many(m) => m.get(key),
        }
    }

    pub fn insert(&mut self, key: OrdTerm, value: Term) -> Option<Term> {
        let v = match self { Dict::Few(v) => v, Dict::Many(m) => return m.insert(key, value) };
        match v.binary_search_by(|(k, _)| k.cmp(&key)) {
            Ok(i) => return Some(std::mem::replace(&mut v[i].1, value)),
            Err(_) if v.len() == Dict::FEW => {
                let mut m: BTreeMap<_, _> = std::mem::take(v).into_iter().collect();
                m.insert(key, value);
                *self = Dict::Many(m);
            }
            Err(i) => {
                if v.len() == v.capacity() { v.reserve_exact(v.len().max(2)); }
                v.insert(i, (key, value));
            }
        }
        None
    }

    pub fn remove(&mut self, key: &OrdTerm) -> Option<Term> {
        match self {
            Dict::Few(v) => v.binary_search_by(|(k, _)| k.cmp(key)).ok().map(|i| v.remove(i).1),
            Dict::Many(m) => m.remove(key),
        }
    }

    pub fn iter(&self) -> impl Iterator<Item = (&OrdTerm, &Term)> {
        let (few, many) = match self { Dict::Few(v) => (Some(v), None), Dict::Many(m) => (None, Some(m)) };
        few.into_iter().flatten().map(|(k, v)| (k, v)).chain(many.into_iter().flatten())
    }
}

/// What most processes never have. It takes memory only while something
/// is in it.
#[derive(Default)]
pub struct Rare(Option<Box<RareFields>>);

pub struct RareFields {
    /// Monitored processes and those monitoring this one, by reference.
    pub monitors: BTreeMap<u64, u64>,
    pub monitored_by: BTreeMap<u64, Box<Monitor>>,
    /// Active aliases of this process.
    pub aliases: Vec<u64>,
    /// How many times suspend_process/1 applies.
    pub suspended: usize,
    /// process_flag/2 settings that differ from the defaults.
    pub flags: BTreeMap<AtomId, Term>,
    /// Who asks, while a request that was authenticated is answered. A new process does not have it.
    pub principal: Option<Term>,
    /// The session of that request, for kylix_session: {what the application sees, where it is}.
    pub session: Option<Term>,
}

struct Unset(RareFields);
// SAFETY: it is empty and never changes.
unsafe impl Sync for Unset {}
static UNSET: Unset = Unset(RareFields { monitors: BTreeMap::new(), monitored_by: BTreeMap::new(), aliases: Vec::new(), suspended: 0, flags: BTreeMap::new(), principal: None, session: None });

impl Rare {
    /// Give the memory back if nothing is left.
    fn trim(&mut self) {
        let Some(r) = &self.0 else { return };
        if r.monitors.is_empty() && r.monitored_by.is_empty() && r.aliases.is_empty() && r.suspended == 0 && r.flags.is_empty() && r.principal.is_none() && r.session.is_none() { self.0 = None; }
    }
}

impl Rare {
    pub fn clear_principal(&mut self) {
        if let Some(r) = &mut self.0 { r.principal = None; r.session = None; }
        self.trim();
    }
}

impl std::ops::Deref for Rare {
    type Target = RareFields;
    #[inline(always)]
    fn deref(&self) -> &RareFields { self.0.as_deref().unwrap_or(&UNSET.0) }
}

impl std::ops::DerefMut for Rare {
    fn deref_mut(&mut self) -> &mut RareFields {
        self.0.get_or_insert_with(|| Box::new(RareFields { monitors: BTreeMap::new(), monitored_by: BTreeMap::new(), aliases: Vec::new(), suspended: 0, flags: BTreeMap::new(), principal: None, session: None }))
    }
}

/// The process table. An empty place reads as an exited process.
pub struct Procs {
    places: Vec<Option<Box<Process>>>,
    /// The empty ones.
    free: BinaryHeap<Reverse<usize>>,
    nobody: Box<Process>,
}

impl Procs {
    fn new() -> Self { Procs { places: vec![], nobody: Box::new(Process { state: ProcState::Exited(Term::Nil), ..Process::new(0, 0, 0) }), free: BinaryHeap::new() } }
    pub fn len(&self) -> usize { self.places.len() }
    pub fn iter(&self) -> impl Iterator<Item = &Process> { (0..self.len()).map(|i| &self[i]) }

    /// Take the first empty place, for the table to shrink from its end.
    fn add(&mut self, p: Process) -> usize {
        let p = Some(Box::new(p));
        match self.free.pop() {
            Some(Reverse(i)) if i < self.places.len() => { self.places[i] = p; i }
            _ => {
                self.free.clear();
                self.places.push(p);
                self.places.len() - 1
            }
        }
    }

    fn remove(&mut self, idx: usize) {
        self.places[idx] = None;
        self.free.push(Reverse(idx));
        while let Some(None) = self.places.last() { self.places.pop(); }
    }
}

impl std::ops::Index<usize> for Procs {
    type Output = Process;
    #[inline(always)]
    fn index(&self, i: usize) -> &Process { match self.places.get(i) { Some(Some(p)) => p, _ => &self.nobody } }
}

impl std::ops::IndexMut<usize> for Procs {
    #[inline(always)]
    fn index_mut(&mut self, i: usize) -> &mut Process { match self.places.get_mut(i) { Some(Some(p)) => p, _ => &mut self.nobody } }
}

impl Process {
    pub fn new(pid: u64, mod_id: usize, pc: usize) -> Self {
        Self {
            pid,
            x: Vec::new(),
            y_stack: Vec::new(),
            frames: Vec::new(),
            cur_base: 0,
            cur_size: 0,
            mod_id,
            pc,
            cp: None,
            mailbox: VecDeque::new(),
            recv_pos: 0,
            mark: (0, 0),
            recv_deadline: None,
            dict: Dict::default(),
            state: ProcState::Runnable,
            links: BTreeSet::new(),
            rare: Rare::default(),
            owner: false,
            queued: false,
            priority: 1,
            skipped: 0,
            reductions: 0,
            alarm: None,
            trap_exit: false,
            name: None,
            group_leader: pid,
            parent: None,
            initial_call: (0, 0, 0),
        }
    }
}

/// Size of a set of X registers.
const REGISTERS: usize = 1024;
/// The most float registers of a function. They are from the last X register down.
const FLOATS: usize = 256;

pub struct VmTimer {
    pub dest: Term,
    pub msg: Term,
    pub is_timer_msg: bool, // true for start_timer ({timeout, Ref, Msg}), false for send_after (Msg)
}

/// A slow call, done by a thread. It gives what makes the answer, back in the VM: terms never leave this thread.
pub type Answer = Box<dyn FnOnce(&mut Vm) -> Result<Term, Exc> + Send>;
pub type Slow = Box<dyn FnOnce() -> Answer + Send>;

pub struct Vm {
    pub atoms: AtomTable,
    pub modules: Vec<BeamModule>,
    pub mod_by_name: IdMap<AtomId, usize>,
    /// Whether some module was purged.
    purged: bool,
    /// The version of a module before the current one, or of a deleted one, until it is purged.
    pub old_code: IdMap<AtomId, usize>,
    /// Memory for the binary being built.
    building: Vec<u8>,
    /// The functions that helpers replace, or add to other modules.
    pub helpers: HashMap<(AtomId, AtomId, usize), Helper>,
    /// Changes with `mod_by_name` and `helpers`.
    pub code_version: u32,
    /// Index of the process running a BIF, the parent of what it spawns.
    pub current: Option<usize>,
    pub system_logger: Option<Term>,
    /// Code accepted by prepare_loading/2, by reference.
    pub prepared: HashMap<u64, BeamModule>,
    /// Recently compiled regular expressions.
    pub regex_cache: HashMap<(Vec<u8>, kylix_bif::regex::Options), Rc<kylix_bif::regex::Regex>>,
    ttys: tty_nif::Ttys,
    pub procs: Procs,
    /// Exited processes whose place is not free yet.
    dead: Vec<usize>,
    /// Register sets of nobody. Their old values are garbage, dropped when the VM goes idle.
    registers: Vec<Vec<Term>>,
    /// Whether M:F/A is served by `try_bif`.
    pub native: IdMap<(AtomId, AtomId, usize), bool>,
    pub pid_to_idx: IdMap<u64, usize>,
    pub run_queue: VecDeque<usize>,
    /// The ones of high and max priority: they run before any other.
    urgent: [VecDeque<usize>; 2],
    pub reductions: u64,
    /// The environment, that os:putenv/2 changes for the programs it starts and not for this one.
    pub env: BTreeMap<std::ffi::OsString, std::ffi::OsString>,
    pub next_pid: u64,
    pub next_port: u64,
    /// The process that runs stops here, by a port.
    pub pause: bool,
    /// Whether to write what the ports have queued when the VM ends.
    pub flush_at_end: bool,
    pub port_data: HashMap<u64, Term>,
    pub next_ref: u64,
    pub ets_tables: IdMap<u64, kylix_bif::ets::Table>,
    pub ets_by_name: HashMap<AtomId, u64>,
    pub registered: HashMap<AtomId, u64>,
    /// The functions made by name, each one once.
    exported: IdMap<(AtomId, AtomId, usize), Term>,
    pub aliases: IdMap<u64, (u64, AliasMode)>, // alias ref_id -> owner pid
    inet: inet_drv::Driver,
    pub sockets: HashMap<u64, inet_drv::Sock>,
    /// The reductions of the part of the turn that runs: all of them, and those done, which are not in the counters yet.
    part: usize,
    pub done: usize,
    /// Set by a native function whose answer comes later: its process waits, and the others go on.
    pub slow: Option<Slow>,
    pub calls: aside::Workers<Answer>,
    /// The processes that wait for `calls`: the arguments, for the trace, and the answer when it is there.
    pub aside: HashMap<u64, (Vec<Term>, Option<Answer>)>,
    /// The native functions that stopped in the middle, one of a process at most. And whether the one that is called now
    /// may stop, and whether it did.
    pub fibers: Vec<Box<fiber::Fiber>>,
    pub may_stop: bool,
    pub began: bool,
    /// When a function stops, others change what it sees through its reference: the compiler must not suppose anything.
    moves: (std::marker::PhantomPinned, std::cell::UnsafeCell<()>),
    pub prim_sockets: Vec<std::rc::Weak<RefCell<socket_nif::Sock>>>,
    /// Timers by time and reference, and the time of each reference.
    pub timers: BTreeMap<(Instant, u64), VmTimer>,
    pub timer_time: HashMap<u64, Instant>,
    /// Processes to wake: time, index and pid. An entry may be outdated, as a
    /// process that keeps receiving with a timeout moves its entry only when it is due.
    sleepers: BinaryHeap<Reverse<(Instant, usize, u64)>>,
    /// While there is work, when to look at the sockets again.
    next_poll: Instant,
    pub app_env: HashMap<(AtomId, AtomId), Term>,
    pub started_apps: Vec<AtomId>,
    pub persistent_terms: BTreeMap<OrdTerm, Term>,
    /// The configuration of each application: application, name and value. They are few, and looked for one by one.
    pub contexts: Vec<(AtomId, AtomId, Term)>,
    pub system_monitor: Option<Term>,
    pub last_now: u128,
    pub files: file_nif::Files,
    pub zlib: HashMap<u64, zlib_nif::Stream>,
    pub unbound_local_ports: std::collections::HashSet<u64>,
    /// What statistics/1 gave last.
    pub statistics: HashMap<&'static str, i128>,
    pub dist: dist::Dist,
    /// Monitors of processes in other nodes, by reference: they end with the connection.
    pub remote_monitors: BTreeMap<u64, (AtomId, Monitor)>,
    pub last_undef: Option<String>,
    pub start_time: Instant,
    pub halted: Option<i32>,
    jit: jit::Jit,
}

#[derive(Debug)]
pub struct Exc {
    pub class: AtomId,
    pub reason: Term,
    pub trace: Trace,
}

/// How the stack trace of an exception starts.
#[derive(Clone, Debug)]
pub enum Trace {
    /// At the current function.
    Here,
    /// The same, in a BIF, with the cause for its error_info.
    Cause(&'static str),
    /// At the current function, optionally with its arguments and error_info.
    Args(Option<Term>, Option<Term>),
    /// At a BIF or an undefined function, called by the current function.
    Frame(Term),
    /// Already complete: raised again, or outside any handler.
    Full(Term),
}

impl Exc {
    pub fn new(class: AtomId, reason: Term) -> Self { Exc { class, reason, trace: Trace::Here } }
}

impl Vm {
    pub fn new() -> Self {
        let atoms = AtomTable::new();
        Self {
            atoms,
            modules: Vec::new(),
            mod_by_name: IdMap::default(),
            old_code: IdMap::default(),
            purged: false,
            building: Vec::new(),
            helpers: HashMap::new(),
            code_version: 1,
            current: None,
            system_logger: None,
            prepared: HashMap::new(),
            regex_cache: HashMap::new(),
            ttys: Default::default(),
            procs: Procs::new(),
            dead: Vec::new(),
            registers: Vec::new(),
            native: IdMap::default(),
            pid_to_idx: IdMap::default(),
            run_queue: VecDeque::new(),
            urgent: Default::default(),
            reductions: 0,
            env: std::env::vars_os().collect(),
            next_pid: 1,
            next_port: 1,
            pause: false,
            flush_at_end: true,
            port_data: HashMap::new(),
            next_ref: 1,
            ets_tables: IdMap::default(),
            ets_by_name: HashMap::new(),
            registered: HashMap::new(),
            exported: IdMap::default(),
            aliases: IdMap::default(),
            inet: Default::default(),
            sockets: HashMap::new(),
            part: 0,
            done: 0,
            slow: None,
            calls: aside::Workers::new(10),
            aside: HashMap::new(), fibers: vec![], may_stop: false, began: false, moves: (std::marker::PhantomPinned, std::cell::UnsafeCell::new(())),
            prim_sockets: Vec::new(),
            timers: BTreeMap::new(),
            timer_time: HashMap::new(),
            sleepers: BinaryHeap::new(),
            next_poll: Instant::now(),
            app_env: HashMap::new(),
            started_apps: Vec::new(),
            persistent_terms: BTreeMap::new(),
            contexts: vec![],
            system_monitor: None,
            last_now: 0,
            files: Default::default(),
            zlib: HashMap::new(),
            unbound_local_ports: std::collections::HashSet::new(),
            statistics: HashMap::new(),
            dist: Default::default(),
            remote_monitors: BTreeMap::new(),
            last_undef: None,
            jit: jit::Jit::default(),
            start_time: Instant::now(),
            halted: None,
        }
    }

    pub fn link_procs(&mut self, pid1: u64, pid2: u64) {
        if pid1 == pid2 { return; }
        if dist::is_external(pid2) { return self.link_remote(pid1, pid2); }
        let alive = |vm: &Self, pid| vm.pid_to_idx.get(&pid).copied().filter(|&i| !matches!(vm.procs[i].state, ProcState::Exited(_)));
        match (alive(self, pid1), alive(self, pid2)) {
            (Some(i1), Some(i2)) => {
                self.procs[i1].links.insert(pid2);
                self.procs[i2].links.insert(pid1);
            }
            _ => {
                let noproc = Term::Atom(self.intern("noproc"));
                self.deliver_exit_signal(Term::Pid(pid2), pid1, noproc, true);
            }
        }
    }

    pub fn unlink_procs(&mut self, pid1: u64, pid2: u64) {
        if dist::is_external(pid2) { return self.unlink_remote(pid1, pid2); }
        if let Some(&i1) = self.pid_to_idx.get(&pid1) {
            self.procs[i1].links.remove(&pid2);
        }
        if let Some(&i2) = self.pid_to_idx.get(&pid2) {
            self.procs[i2].links.remove(&pid1);
        }
    }

    /// Process `pid` has just made a reference.
    pub fn mark(&mut self, pid: u64, reference: u64) {
        if let Some(&i) = self.pid_to_idx.get(&pid) { let p = &mut self.procs[i]; p.mark = (reference, p.mailbox.len()); }
    }

    pub fn monitor_proc(&mut self, watcher: u64, target: Option<u64>, object: Term, tag: Option<Term>, alias: Option<AliasMode>) -> u64 {
        let reference = self.next_ref;
        self.next_ref += 1;
        self.mark(watcher, reference);
        if let Some(mode) = alias { self.add_alias(reference, watcher, mode); }
        let tag = tag.unwrap_or_else(|| Term::Atom(self.intern("DOWN")));
        let monitor = Monitor { reference, watcher, tag, object };
        let alive = target.and_then(|t| self.pid_to_idx.get(&t).copied())
            .filter(|&i| !matches!(self.procs[i].state, ProcState::Exited(_)));
        match alive {
            Some(i) => {
                self.procs[i].rare.monitored_by.insert(reference, Box::new(monitor));
                if let Some(&w) = self.pid_to_idx.get(&watcher) { self.procs[w].rare.monitors.insert(reference, target.unwrap()); }
            }
            None => { let noproc = Term::Atom(self.intern("noproc")); self.send_down(monitor, noproc); }
        }
        reference
    }

    pub fn send_down(&mut self, m: Monitor, reason: Term) {
        if dist::is_external(m.watcher) { return self.down_remote(m, reason); }
        self.end_monitor_alias(m.reference);
        if let Some(&w) = self.pid_to_idx.get(&m.watcher) { self.procs[w].rare.monitors.remove(&m.reference); }
        let process = Term::Atom(self.intern("process"));
        let msg = Term::tuple(vec![m.tag, Term::Ref(m.reference), process, m.object, reason]);
        let _ = self.send_msg(&Term::Pid(m.watcher), msg);
    }

    /// Aliases made with `demonitor` or `reply_demonitor` end with their monitor.
    pub fn end_monitor_alias(&mut self, reference: u64) {
        if matches!(self.aliases.get(&reference), Some((_, AliasMode::Demonitor | AliasMode::ReplyDemonitor))) {
            self.remove_alias(reference);
        }
    }

    pub fn add_alias(&mut self, reference: u64, owner: u64, mode: AliasMode) {
        self.aliases.insert(reference, (owner, mode));
        if let Some(&i) = self.pid_to_idx.get(&owner) { self.procs[i].rare.aliases.push(reference); }
    }

    pub fn remove_alias(&mut self, reference: u64) {
        let Some((owner, _)) = self.aliases.remove(&reference) else { return };
        if let Some(&i) = self.pid_to_idx.get(&owner) {
            let list = &mut self.procs[i].rare.aliases;
            // The newest ones usually end first.
            if let Some(at) = list.iter().rposition(|r| *r == reference) { list.swap_remove(at); }
        }
    }

    /// Note that a process owns something that ends with it.
    pub fn mark_owner(&mut self, pid: u64) {
        if let Some(&i) = self.pid_to_idx.get(&pid) { self.procs[i].owner = true; }
    }

    fn forget_monitor(&mut self, reference: u64, target: u64) {
        if let Some(&t) = self.pid_to_idx.get(&target) { self.procs[t].rare.monitored_by.remove(&reference); }
        else { self.demonitor_remote(reference); }
    }

    /// Returns whether the monitor was still active.
    pub fn demonitor_proc(&mut self, watcher_pid: u64, ref_id: u64) -> bool {
        let mut found = self.demonitor_port(ref_id);
        let Some(&wi) = self.pid_to_idx.get(&watcher_pid) else { return found };
        if let Some(target) = self.procs[wi].rare.monitors.remove(&ref_id) {
            self.forget_monitor(ref_id, target);
            found = true;
        }
        self.end_monitor_alias(ref_id);
        found
    }

    /// The signal of exit/2, where `kill` can not be trapped, or that of what is linked and ended.
    pub fn deliver_exit_signal(&mut self, from: Term, to_pid: u64, reason: Term, linked: bool) {
        let normal_a = self.intern("normal");
        let kill_a = self.intern("kill");
        let killed_a = self.intern("killed");
        let big_exit_a = self.intern("EXIT");
        let is_kill = matches!(reason, Term::Atom(a) if a == kill_a);
        let is_normal = matches!(reason, Term::Atom(a) if a == normal_a);
        let idx = match self.pid_to_idx.get(&to_pid) {
            Some(&i) => i,
            None => return,
        };
        if matches!(self.procs[idx].state, ProcState::Exited(_)) { return; }
        if is_kill && !linked {
            self.exit_process_idx(idx, Term::Atom(killed_a));
        } else if self.procs[idx].trap_exit {
            let msg = Term::tuple(vec![Term::Atom(big_exit_a), from, reason]);
            let _ = self.send_msg(&Term::Pid(to_pid), msg);
        } else if !is_normal {
            self.exit_process_idx(idx, reason);
        }
    }

    pub fn exit_process_idx(&mut self, idx: usize, reason: Term) {
        if matches!(self.procs[idx].state, ProcState::Exited(_)) { return; }
        if let Some(i) = self.fibers.iter().position(|f| f.idx == idx) {
            self.finish_fiber(i);
            self.fibers.swap_remove(i);
        }
        let pid = self.procs[idx].pid;
        self.procs[idx].state = ProcState::Exited(reason.clone());
        if let Some(name) = self.procs[idx].name.take() {
            if self.registered.get(&name) == Some(&pid) {
                self.registered.remove(&name);
                if self.is_alive() && self.atoms.get(name) == "net_kernel" { self.leave_network(); }
            }
        }
        if self.procs[idx].owner {
            self.dist_owner_exited(pid);
            self.release_ports(pid, &reason);
            kylix_bif::ets::owner_exited(self, pid);
            self.files.owner_exited(pid);
            self.zlib.retain(|_, z| !z.owned_by(pid));
            socket_nif::owner_exited(self, pid);
        }
        let links = std::mem::take(&mut self.procs[idx].links);
        let mut monitored_by = BTreeMap::new();
        if let Some(rare) = std::mem::take(&mut self.procs[idx].rare).0 {
            for (reference, target) in rare.monitors { self.forget_monitor(reference, target); }
            for reference in rare.aliases { self.aliases.remove(&reference); }
            monitored_by = rare.monitored_by;
        }
        for linked_pid in links {
            if dist::is_external(linked_pid) { self.exit_remote(pid, linked_pid, reason.clone(), true); continue; }
            if let Some(&li) = self.pid_to_idx.get(&linked_pid) {
                self.procs[li].links.remove(&pid);
            }
            self.deliver_exit_signal(Term::Pid(pid), linked_pid, reason.clone(), true);
        }
        for monitor in monitored_by.into_values() { self.send_down(*monitor, reason.clone()); }
        self.dead.push(idx);
    }

    /// Free the place of an exited process, once nothing refers to its index.
    fn bury(&mut self, idx: usize) {
        self.park(idx);
        self.pid_to_idx.remove(&self.procs[idx].pid);
        self.procs.remove(idx);
    }

    /// fun M:F/A
    pub fn export_fun(&mut self, module: AtomId, func: AtomId, arity: usize) -> Term {
        self.exported.entry((module, func, arity)).or_insert_with(|| Term::Fun(Rc::new(FunVal::Export { module, func, arity }))).clone()
    }

    pub fn make_handle(&mut self, resource: Resource) -> Term {
        let id = self.next_ref;
        self.next_ref += 1;
        Term::Handle(Rc::new(Handle { id, resource }))
    }

    fn enqueue(&mut self, idx: usize) {
        if std::mem::replace(&mut self.procs[idx].queued, true) { return; }
        match self.procs[idx].priority { n @ 2.. => self.urgent[n as usize - 2].push_back(idx), _ => self.run_queue.push_back(idx) }
    }

    /// Set the priority of a new process, that is the last of the queue.
    pub fn prioritize(&mut self, idx: usize, name: AtomId, priority: u8) {
        let key = self.intern("priority");
        let p = &mut self.procs[idx];
        p.priority = priority;
        p.rare.flags.insert(key, Term::Atom(name));
        if priority > 1 && self.run_queue.pop_back_if(|i| *i == idx).is_some() { self.urgent[priority as usize - 2].push_back(idx); }
    }

    /// The process to run now. One of low priority lets others pass seven times.
    fn next_to_run(&mut self) -> Option<usize> {
        for queue in self.urgent.iter_mut().rev() { if let Some(idx) = queue.pop_front() { return Some(idx); } }
        loop {
            let idx = self.run_queue.pop_front()?;
            let p = &mut self.procs[idx];
            if p.priority != 0 || self.run_queue.is_empty() || p.skipped == 7 { p.skipped = 0; return Some(idx); }
            p.skipped += 1;
            self.run_queue.push_back(idx);
        }
    }

    fn idle(&self) -> bool { self.run_queue.is_empty() && self.urgent.iter().all(|q| q.is_empty()) }

    /// Mark a process as runnable again.
    pub fn resume(&mut self, idx: usize) {
        self.procs[idx].state = ProcState::Runnable;
        self.enqueue(idx);
    }

    /// Give a full register set to a process about to run.
    fn unpark(&mut self, idx: usize) {
        if self.procs[idx].x.len() == REGISTERS { return; }
        let mut x = self.registers.pop().unwrap_or_else(|| vec![Term::Nil; REGISTERS]);
        let p = &mut self.procs[idx];
        for (slot, arg) in x.iter_mut().zip(p.x.drain(..)) { *slot = arg; }
        p.x = x;
    }

    /// Take the registers of a process without live values in them, and the
    /// memory left over from a deeper stack or a longer message queue.
    fn park(&mut self, idx: usize) {
        let p = &mut self.procs[idx];
        let x = std::mem::take(&mut p.x);
        p.rare.trim();
        if p.y_stack.capacity() > 64 && p.y_stack.len() < p.y_stack.capacity() / 4 { p.y_stack.shrink_to(p.y_stack.len() * 2); }
        if p.frames.capacity() > 64 && p.frames.len() < p.frames.capacity() / 4 { p.frames.shrink_to(p.frames.len() * 2); }
        if p.mailbox.capacity() > 64 && p.mailbox.len() < p.mailbox.capacity() / 4 { p.mailbox.shrink_to(p.mailbox.len() * 2); }
        if x.len() == REGISTERS && self.registers.len() < 64 { self.registers.push(x); }
    }

    /// Wait in a receive until a message or the deadline.
    fn sleep(&mut self, idx: usize, deadline: Option<Instant>) -> StepOutcome {
        self.park(idx);
        let p = &mut self.procs[idx];
        p.state = ProcState::Waiting(deadline);
        if let Some(d) = deadline {
            if p.alarm.is_none_or(|a| d < a) {
                p.alarm = Some(d);
                self.sleepers.push(Reverse((d, idx, p.pid)));
                if self.sleepers.len() > 2 * self.procs.len() + 1024 {
                    let procs = &self.procs;
                    self.sleepers.retain(|Reverse((at, idx, pid))| procs[*idx].pid == *pid && procs[*idx].alarm == Some(*at));
                }
            }
        }
        StepOutcome::Waiting
    }

    /// Wake the processes whose receive timed out. Gives the time of the next one.
    fn wake_sleepers(&mut self, now: Instant) -> Option<Instant> {
        while let Some(&Reverse((at, idx, pid))) = self.sleepers.peek() {
            let p = &mut self.procs[idx];
            let current = p.pid == pid && p.alarm == Some(at);
            if current && at > now && !matches!(p.state, ProcState::Waiting(None)) { return Some(at); }
            self.sleepers.pop();
            if !current { continue; }
            p.alarm = None;
            match p.state {
                ProcState::Waiting(Some(d)) if d <= now => self.resume(idx),
                // It has received something and sleeps again, until later.
                ProcState::Waiting(Some(d)) => { p.alarm = Some(d); self.sleepers.push(Reverse((d, idx, pid))); }
                _ => {}
            }
        }
        None
    }

    pub fn add_timer(&mut self, deadline: Instant, timer: VmTimer) -> u64 {
        let reference = self.next_ref;
        self.next_ref += 1;
        self.timers.insert((deadline, reference), timer);
        self.timer_time.insert(reference, deadline);
        reference
    }

    /// Remove a timer. Gives the time it was set to.
    pub fn cancel_timer(&mut self, reference: u64) -> Option<Instant> {
        let deadline = self.timer_time.remove(&reference)?;
        self.timers.remove(&(deadline, reference));
        Some(deadline)
    }

    pub fn make_undef(&mut self, module: AtomId, function: AtomId, args: &[Term]) -> Exc {
        let info = format!("{}:{}/{}", self.atoms.get(module), self.atoms.get(function), args.len());
        if std::env::var_os("KYLIX_TRACE_UNDEF").is_some() { eprintln!("[KYLIX_UNDEF] {}", info); }
        self.last_undef = Some(info);
        let mut e = self.make_error("undef");
        e.trace = Trace::Frame(Term::tuple(vec![Term::Atom(module), Term::Atom(function), Term::list(args.to_vec()), Term::Nil]));
        e
    }

    /// Errors raised by a BIF show the BIF itself and where to find a description.
    fn bif_error(&mut self, module: AtomId, function: AtomId, args: &[Term], mut e: Exc) -> Exc {
        if matches!(e.trace, Trace::Here | Trace::Cause(_)) {
            let (m, f) = (self.atoms.get(module).to_string(), self.atoms.get(function).to_string());
            let (m, f) = (m.as_str(), f.as_str());
            if m == "erlang" && matches!((f, args.len()), ("error", 1..=3) | ("exit" | "throw", 1)) { return e; }
            let errors = match m {
                "ets" | "lists" | "maps" | "binary" | "unicode" | "math" | "re" | "io" | "string" => "erl_stdlib_errors",
                "os" | "code" | "file" | "erl_ddll" | "net_kernel" | "error_logger" => "erl_kernel_errors",
                _ => "erl_erts_errors",
            };
            let keys = [self.intern("module"), self.intern(errors), self.intern("error_info")].map(Term::Atom);
            let [key, errors, tag] = keys;
            let mut info: TermMap = [(OrdTerm(key), errors)].into_iter().collect();
            if let Trace::Cause(cause) = e.trace { info.insert(OrdTerm(Term::Atom(self.intern("cause"))), Term::Atom(self.intern(cause))); }
            let info = Term::tuple(vec![tag, Term::Map(Rc::new(info))]);
            let call = vec![Term::Atom(module), Term::Atom(function), Term::list(args.to_vec()), Term::list(vec![info])];
            e.trace = Trace::Frame(Term::tuple(call));
        }
        e
    }

    pub fn intern(&mut self, s: &str) -> AtomId {
        let id = self.atoms.intern(s);
        id
    }

    pub fn load_module_bytes(&mut self, bytes: &[u8]) -> Result<usize, String> {
        let module = load_beam_bytes(bytes, &mut self.atoms)?;
        Ok(self.install(module))
    }

    pub fn install(&mut self, m: BeamModule) -> usize {
        // Processes and funs keep using the version they started with.
        let name = m.name;
        // The funs of the same code are again as they were.
        let idx = if self.purged { self.modules.iter().position(|o| o.gone() && o.name == name && o.md5 == m.md5) } else { None }.unwrap_or(self.modules.len());
        let in_use = self.remove_helper(name);
        self.forget_target(name);
        if let Some(old) = self.mod_by_name.insert(name, idx) { self.old_code.insert(name, old); }
        assert!(idx < MOST_MODULES, "too many modules");
        if idx < self.modules.len() { self.modules[idx] = m; } else { self.modules.push(m); }
        // The new version of a helper in use takes its place.
        if in_use { if let Some(spec) = self.helper_spec(&self.modules[idx]) { self.insert_helper(name, spec); } }
        self.apply_helpers(name);
        self.code_version += 1;
        idx
    }

    /// Forget a module. False if it is not loaded.
    pub fn uninstall(&mut self, m: AtomId) -> bool {
        self.code_version += 1;
        self.remove_helper(m);
        self.forget_target(m);
        let Some(id) = self.mod_by_name.remove(&m) else { return false };
        self.old_code.insert(m, id);
        true
    }

    /// Whether a process runs a version of a module, or returns to it.
    pub fn runs(&self, proc_idx: usize, id: usize) -> bool {
        let p = &self.procs[proc_idx];
        !matches!(p.state, ProcState::Exited(_))
            && (p.mod_id == id || p.cp.into_iter().chain(p.frames.iter().filter_map(|f| f.saved_cp)).any(|r| r.at().0 == id))
    }

    /// Forget the old version of a module: whether there was one, and whether a process ended for that. As in ERTS,
    /// who runs it is killed, or if not `hard`, nothing is done. Funs do not count: they are badfun after this.
    pub fn purge(&mut self, m: AtomId, me: usize, hard: bool) -> (bool, bool) {
        let Some(&id) = self.old_code.get(&m) else { return (false, false) };
        let users: Vec<usize> = (0..self.procs.len()).filter(|&i| self.runs(i, id)).collect();
        // Who asks can not go on without its code.
        if !users.is_empty() && !hard || users.contains(&me) { return (true, false); }
        let (from, kill) = (Term::Pid(self.procs[me].pid), Term::Atom(self.intern("kill")));
        for i in &users { self.deliver_exit_signal(from.clone(), self.procs[*i].pid, kill.clone(), false); }
        self.old_code.remove(&m);
        let old = &mut self.modules[id];
        // What its funs say of themselves stays.
        *old = BeamModule { name: m, lambdas: std::mem::take(&mut old.lambdas), md5: std::mem::take(&mut old.md5), atoms: vec![], imports: vec![], exports: IdMap::default(), locals: IdMap::default(),
            literals: vec![], strings: vec![], packed: Default::default(), on_load: false, code: vec![], compact: None, labels: vec![], functions: vec![], lines: Default::default(), attrs: Term::Nil,
            compile_info: Term::Nil, native_records: HashMap::new() };
        self.code_version += 1;
        self.purged = true;
        (true, !users.is_empty())
    }

    /// What `-helper(Module)` or `-helper({Module, Vsn})` and `-replace([F/A])` say.
    fn helper_spec(&self, m: &BeamModule) -> Option<HelperSpec> {
        let (target, version) = match self.attribute(m, "helper").first()? {
            Term::Atom(t) => (*t, None),
            Term::Tuple(t) => match &t[..] { [Term::Atom(m), v] => (*m, Some(v.clone())), _ => return None },
            _ => return None,
        };
        let replace = self.attribute(m, "replace").iter().filter_map(|t| match t {
            Term::Tuple(t) => match t[..] { [Term::Atom(f), Term::Int(a)] => Some((f, a as usize)), _ => None },
            _ => None,
        }).collect();
        let functions = m.exports.keys().copied().filter(|(f, _)| self.atoms.get(*f) != "module_info").collect();
        Some(HelperSpec { target, version, replace, functions })
    }

    /// The values of an attribute, without the lists around them.
    fn attribute(&self, m: &BeamModule, name: &str) -> Vec<Term> {
        let mut out = vec![];
        for item in m.attrs.to_vec().unwrap_or_default() {
            if let Term::Tuple(t) = &item {
                if let [Term::Atom(key), value] = &t[..] { if self.atoms.get(*key) == name { flatten(value, &mut out); } }
            }
        }
        out
    }

    /// Put a loaded module in use as a helper: all of its functions or none.
    pub fn use_helper(&mut self, name: AtomId) -> Result<(), HelperError> {
        let module = self.mod_by_name.get(&name).map(|&id| &self.modules[id]);
        let spec = module.and_then(|m| self.helper_spec(m)).ok_or((None, "not_a_helper"))?;
        self.check_helper(name, &spec)?;
        self.remove_helper(name);
        self.insert_helper(name, spec);
        self.code_version += 1;
        Ok(())
    }

    /// Give back the original functions. False if the module is not in use as a helper.
    pub fn drop_helper(&mut self, name: AtomId) -> bool {
        self.code_version += 1;
        self.remove_helper(name)
    }

    /// Whether a new version of a module can take the place of the one in use as a helper.
    pub fn check_new_helper(&mut self, m: &BeamModule) -> Result<(), HelperError> {
        if !self.helpers.values().any(|h| h.by == m.name) { return Ok(()); }
        let Some(spec) = self.helper_spec(m) else { return Ok(()) };
        self.check_helper(m.name, &spec)
    }

    fn check_helper(&mut self, name: AtomId, spec: &HelperSpec) -> Result<(), HelperError> {
        let key = |&(f, arity): &(AtomId, usize)| (spec.target, f, arity);
        if let Some(r) = spec.replace.iter().find(|r| !spec.functions.contains(r)) { return Err((Some(key(r)), "not_exported")); }
        for function in &spec.functions {
            let key = key(function);
            if self.helpers.get(&key).is_some_and(|h| h.by != name) { return Err((Some(key), "in_another_helper")); }
            let Some(&id) = self.mod_by_name.get(&spec.target) else { continue };
            if let Some(why) = self.helper_problem(id, key, spec.replace.contains(function), &spec.version) { return Err((Some(key), why)); }
        }
        Ok(())
    }

    fn insert_helper(&mut self, name: AtomId, spec: HelperSpec) {
        for (f, arity) in spec.functions {
            let helper = Helper { by: name, replace: spec.replace.contains(&(f, arity)), version: spec.version.clone(), state: HelperState::Waiting };
            self.helpers.entry((spec.target, f, arity)).or_insert(helper);
        }
        self.apply_helpers(spec.target);
    }

    /// Whether the compiler put copies of a function where it is called.
    fn is_inlined(&self, id: usize, f: AtomId, arity: usize) -> bool {
        let name = format!("{}/{arity}", self.atoms.get(f));
        self.modules[id].compile_info.to_vec().unwrap_or_default().iter().any(|item| matches!(item, Term::Tuple(t) if matches!(&t[..],
            [Term::Atom(key), Term::Bin(names)] if self.atoms.get(*key) == "inlined" && names.to_bytes_aligned().split(|c| *c == b' ').any(|n| n == name.as_bytes()))))
    }

    /// Why a helper can not add or replace a function of a loaded module.
    fn helper_problem(&mut self, id: usize, (m, f, arity): (AtomId, AtomId, usize), replace: bool, version: &Option<Term>) -> Option<&'static str> {
        if let Some(version) = version {
            let (mut wanted, found) = (vec![], self.attribute(&self.modules[id], "vsn"));
            flatten(version, &mut wanted);
            if wanted.len() != found.len() || wanted.iter().zip(&found).any(|(a, b)| term_cmp(a, b, true) != Ordering::Equal) { return Some("other_version"); }
        }
        let exists = self.module(id).find(f, arity).is_some();
        match (replace, exists) {
            (true, false) => Some("no_such_function"),
            (false, true) => Some("not_in_replace"),
            (true, true) if m == atom::ERLANG && kylix_bif::is_instruction(self.atoms.get(f), arity) => Some("is_an_instruction"),
            (true, true) if self.is_inlined(id, f, arity) => Some("is_inlined"),
            _ => None,
        }
    }

    /// Apply to a loaded module what its helpers say.
    fn apply_helpers(&mut self, m: AtomId) {
        let Some(&id) = self.mod_by_name.get(&m) else { return };
        let waiting: Vec<_> = self.helpers.iter().filter(|(k, h)| k.0 == m && h.state == HelperState::Waiting).map(|(k, h)| (*k, h.clone())).collect();
        let mut bad = HashMap::new();
        for (key, h) in &waiting {
            if let Some(why) = self.helper_problem(id, *key, h.replace, &h.version) { bad.insert(h.by, (*key, why)); }
        }
        for (by, (key, why)) in &bad { eprintln!("Helper {} ignored. {}: {why}", self.atoms.get(*by), self.mfa_text(*key)); }
        for (key, h) in waiting {
            let state = match bad.get(&h.by) {
                Some((_, why)) => HelperState::Ignored(why),
                None => { if h.replace { self.redirect(key, Some(h.by)); } HelperState::Active }
            };
            self.helpers.get_mut(&key).unwrap().state = state;
        }
    }

    /// Undo what a module did as a helper. False if it did nothing.
    fn remove_helper(&mut self, by: AtomId) -> bool {
        let keys: Vec<_> = self.helpers.iter().filter(|(_, h)| h.by == by).map(|(k, _)| *k).collect();
        for key in &keys {
            if self.replaced(key.0, key.1, key.2) { self.redirect(*key, None); }
            self.helpers.remove(key);
        }
        !keys.is_empty()
    }

    /// The helpers of a module that goes away wait for the next version.
    fn forget_target(&mut self, m: AtomId) {
        for (_, h) in self.helpers.iter_mut().filter(|(k, _)| k.0 == m) { h.state = HelperState::Waiting; }
    }

    fn redirect(&mut self, (m, f, arity): (AtomId, AtomId, usize), to: Option<AtomId>) {
        let inherited = self.intern(&format!("{INHERITED}{}", self.atoms.get(f)));
        if let Some(&id) = self.mod_by_name.get(&m) {
            self.module(id);
            self.modules[id].redirect(f, arity, inherited, to, &self.atoms);
            // Its operations are made again, and those in machine code do not belong to them.
            self.leave_machine_code();
            self.code_version += 1;
        }
    }

    /// From now on the calls that wait return to the interpreter.
    fn leave_machine_code(&mut self) {
        for i in 0..self.procs.len() {
            let p = &mut self.procs[i];
            p.cp = p.cp.and_then(Return::plain);
            for f in &mut p.frames { f.saved_cp = f.saved_cp.and_then(Return::plain); }
        }
    }

    /// Whether a function is in Rust, and the one to call with no more: also for some that are in Erlang.
    fn find_bif(&mut self, (m, f, arity): (AtomId, AtomId, usize)) -> (bool, Option<kylix_bif::Direct>) {
        let (native, module, function) = (kylix_bif::is_native(self, m, f, arity), self.atoms.get(m), self.atoms.get(f));
        (native, if native { kylix_bif::direct(module, function, arity) } else if self.replaced(m, f, arity) { None } else { kylix_bif::quick(module, function, arity) })
    }

    #[inline]
    pub fn context(&self, app: AtomId, name: AtomId) -> Option<&Term> { self.contexts.iter().find(|c| c.0 == app && c.1 == name).map(|c| &c.2) }

    /// Whether a helper replaces M:F/A.
    pub fn replaced(&self, m: AtomId, f: AtomId, arity: usize) -> bool {
        !self.helpers.is_empty() && self.helpers.get(&(m, f, arity)).is_some_and(|h| h.replace && h.state == HelperState::Active)
    }

    fn mfa_text(&self, (m, f, arity): (AtomId, AtomId, usize)) -> String { format!("{}:{}/{arity}", self.atoms.get(m), self.atoms.get(f)) }

    /// Load the helpers of KYLIX_HELPERS: .beam files, or directories with them.
    fn load_helpers(&mut self, list: &str) -> Result<(), String> {
        for path in list.split(':').filter(|p| !p.is_empty()) {
            let fail = |e: std::io::Error| format!("{path}: {e}");
            let mut files = vec![std::path::PathBuf::from(path)];
            if files[0].is_dir() {
                files = fs::read_dir(path).map_err(fail)?.flatten().map(|e| e.path()).filter(|p| p.extension().is_some_and(|e| e == "beam")).collect();
                files.sort();
            }
            for file in files {
                let name = file.display();
                let module = load_beam_bytes(&fs::read(&file).map_err(|e| format!("{name}: {e}"))?, &mut self.atoms).map_err(|e| format!("{name}: {e}"))?;
                let helper = module.name;
                self.install(module);
                if let Err((mfa, why)) = self.use_helper(helper) {
                    let text = format!("{name}: {}{why}", mfa.map_or(String::new(), |mfa| self.mfa_text(mfa) + ": "));
                    if why != "other_version" { return Err(text); }
                    eprintln!("Helper ignored. {text}");
                }
            }
        }
        Ok(())
    }

    /// An exported function of a loaded module, or one that a helper adds to it: module and label.
    pub fn resolve_export(&self, m: AtomId, f: AtomId, arity: usize) -> Option<(usize, usize)> {
        let &id = self.mod_by_name.get(&m)?;
        if let Some(&label) = self.modules[id].exports.get(&(f, arity)) { return Some((id, label)); }
        if self.helpers.is_empty() { return None; }
        let by = self.helpers.get(&(m, f, arity)).filter(|h| !h.replace && h.state == HelperState::Active)?.by;
        let &id = self.mod_by_name.get(&by)?;
        Some((id, *self.modules[id].exports.get(&(f, arity))?))
    }

    /// Address of an exported BEAM function.
    fn find_export(&mut self, m: AtomId, f: AtomId, arity: usize) -> Option<(usize, usize)> {
        self.ensure_module(m)?;
        let (id, label) = self.resolve_export(m, f, arity)?;
        Some((id, self.entry(id, label)))
    }

    /// A loaded module. Those that ERTS has from the start are loaded when first used.
    pub fn ensure_module(&mut self, mod_atom: AtomId) -> Option<usize> {
        if let Some(&idx) = self.mod_by_name.get(&mod_atom) { return Some(idx); }
        let (_, bytes) = kylix_bif::ERTS_MODULES.iter().find(|m| m.0 == self.atoms.get(mod_atom))?;
        self.load_module_bytes(bytes).ok()
    }

    /// Start a process at a loaded function. `initial` is what process_info shows.
    fn spawn_at(&mut self, mod_id: usize, pc: usize, args: impl Iterator<Item = Term>, initial: (AtomId, AtomId, usize)) -> u64 {
        let pid = self.next_pid;
        self.next_pid += 1;
        let mut p = Process::new(pid, mod_id, pc);
        p.x = args.collect();
        p.initial_call = initial;
        let parent = self.current.filter(|&i| !matches!(self.procs[i].state, ProcState::Exited(_)));
        p.parent = parent.map(|i| self.procs[i].pid);
        p.group_leader = parent.map_or(pid, |i| self.procs[i].group_leader);
        let idx = self.procs.add(p);
        self.pid_to_idx.insert(pid, idx);
        self.enqueue(idx);
        pid
    }

    pub fn spawn_mfa(&mut self, module: AtomId, function: AtomId, args: &[Term]) -> Result<u64, Exc> {
        let initial = (module, function, args.len());
        if let Some((mod_id, pc)) = self.find_export(module, function, args.len()) {
            return Ok(self.spawn_at(mod_id, pc, args.iter().cloned(), initial));
        }
        // A BIF, a module still to be loaded, or undef inside the new process.
        let (boot, apply) = (self.intern("kylix_boot"), self.intern("apply"));
        let mod_id = self.ensure_module(boot).ok_or_else(|| self.make_error("undef"))?;
        let pc = self.entry(mod_id, self.modules[mod_id].exports[&(apply, 3)]);
        let call = [Term::Atom(module), Term::Atom(function), Term::list(args.to_vec())];
        Ok(self.spawn_at(mod_id, pc, call.into_iter(), initial))
    }

    pub fn spawn_fun(&mut self, fun_term: &Term) -> Result<u64, Exc> {
        match fun_term {
            // As in call_fun, in the new process.
            Term::Fun(fv) if match &**fv { FunVal::Local { code, arity: 0, .. } => self.modules[*code].gone(), FunVal::Unknown { arity: 0, .. } => true, _ => false } => {
                let (erlang, apply) = (self.intern("erlang"), self.intern("apply"));
                self.spawn_mfa(erlang, apply, &[fun_term.clone(), Term::Nil])
            }
            Term::Fun(fv) => match &**fv {
                FunVal::Local { code, entry_label, arity: 0, env, .. } => {
                    let pc = self.entry(*code, *entry_label);
                    let initial = (self.intern("erlang"), self.intern("apply"), 2);
                    Ok(self.spawn_at(*code, pc, env.iter().cloned(), initial))
                }
                FunVal::Export { module, func, arity: 0 } => self.spawn_mfa(*module, *func, &[]),
                _ => Err(self.make_error("badarg")),
            },
            _ => Err(self.make_error("badarg")),
        }
    }

    pub fn make_error(&mut self, reason: &str) -> Exc {
        Exc::new(self.intern("error"), Term::Atom(self.intern(reason)))
    }

    /// An error whose description depends on a cause, for error_info.
    pub fn error_cause(&mut self, reason: &str, cause: &'static str) -> Exc {
        let mut e = self.make_error(reason);
        e.trace = Trace::Cause(cause);
        e
    }

    pub fn make_error_tuple(&mut self, tag: &str, val: Term) -> Exc {
        Exc::new(self.intern("error"), Term::tuple(vec![Term::Atom(self.intern(tag)), val]))
    }

    pub fn send_msg(&mut self, dest: &Term, msg: Term) -> Result<Term, Exc> {
        let pid = match dest {
            Term::Pid(p) if !dist::is_external(*p) => *p,
            Term::Pid(_) | Term::Handle(_) => {
                let node = self.atoms.nodes.node(dest).unwrap();
                self.send_remote(node, dest.clone(), msg.clone());
                return Ok(msg);
            }
            Term::Port(id) => { self.port_message(*id, &msg); return Ok(msg); }
            Term::Ref(r) => match self.aliases.get(r).copied() {
                Some((p, mode)) => {
                    match mode {
                        AliasMode::ReplyDemonitor => { self.demonitor_proc(p, *r); }
                        AliasMode::Reply => self.remove_alias(*r),
                        _ => {}
                    }
                    p
                }
                None => return Ok(msg), // inactive/unaliased ref silently drops per OTP spec
            },
            Term::Atom(name) => match self.registered.get(name) {
                Some(&p) => p,
                None => return Err(self.make_error("badarg")),
            },
            Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                (Term::Atom(name), Term::Atom(node)) if *node == self.atoms.nodes.this => {
                    match self.registered.get(name) {
                        Some(&p) => p,
                        None => return Ok(msg), // {Name, Node} ! Msg silently drops if unregistered
                    }
                }
                (Term::Atom(_), Term::Atom(node)) => { self.send_remote(*node, v[0].clone(), msg.clone()); return Ok(msg); }
                _ => return Err(self.make_error("badarg")),
            },
            _ => return Err(self.make_error("badarg")),
        };
        if let Some(&idx) = self.pid_to_idx.get(&pid) {
            let proc = &mut self.procs[idx];
            if !matches!(proc.state, ProcState::Exited(_)) {
                proc.mailbox.push_back(msg.clone());
                if matches!(proc.state, ProcState::Waiting(_)) { self.resume(idx); }
            }
        }
        Ok(msg)
    }

    /// Run what is due. While there is work, looking at the sockets takes at most a tenth of the time.
    fn wake_timers(&mut self) {
        let now = Instant::now();
        while let Some(entry) = self.timers.first_entry() {
            let (deadline, reference) = *entry.key();
            if deadline > now { break; }
            let t = entry.remove();
            self.timer_time.remove(&reference);
            let msg = if t.is_timer_msg {
                Term::tuple(vec![Term::Atom(self.intern("timeout")), Term::Ref(reference), t.msg])
            } else { t.msg };
            let _ = self.send_msg(&t.dest, msg);
        }
        self.wake_sleepers(now);
        if now >= self.next_poll {
            self.poll_sockets(Duration::ZERO);
            let end = Instant::now();
            self.next_poll = end + (10 * (end - now)).max(Duration::from_micros(50));
        }
    }

    pub fn run_scheduler(&mut self, root_pid: u64) -> Result<Term, Exc> {
        let root_idx = *self.pid_to_idx.get(&root_pid).unwrap();
        loop {
            if let Some(_code) = self.halted {
                return Ok(Term::Atom(self.intern("ok")));
            }
            if memory::tick(Instant::now()) {
                kylix_bif::ets::cool(self);
                list::cool();
                // What the last to have these registers left in them, when there is always something to run.
                for x in &mut self.registers { x.fill(Term::Nil); }
                // Room left over from when there were many processes.
                macro_rules! shrink { ($($v:expr),*) => { $(if $v.capacity() > 1024 && $v.len() < $v.capacity() / 4 { $v.shrink_to($v.len() * 2); })* }; }
                shrink!(self.procs.places, self.procs.free, self.pid_to_idx, self.run_queue, self.dead, self.sleepers);
            }
            self.wake_timers();
            self.deliver_signals();
            while let Some(idx) = self.dead.pop() {
                // One in the run queue is buried when its turn comes.
                if idx != root_idx && !self.procs[idx].queued { self.bury(idx); }
            }
            if let Some(idx) = self.next_to_run() {
                self.procs[idx].queued = false;
                if matches!(self.procs[idx].state, ProcState::Exited(_)) { self.dead.push(idx); continue; }
                if !matches!(self.procs[idx].state, ProcState::Runnable) || self.procs[idx].rare.suspended > 0 { continue; }
                self.unpark(idx);
                list::turn();
                list::sweep();
                memory::turn();
                let out = self.step_proc(idx, if self.jit.eager { 97 } else { 2000 });
                match out {
                    StepOutcome::Yield => {
                        if matches!(self.procs[idx].state, ProcState::Runnable) { self.enqueue(idx); }
                    }
                    StepOutcome::Done(v) => {
                        let normal_a = self.intern("normal");
                        self.exit_process_idx(idx, Term::Atom(normal_a));
                        if idx == root_idx {
                            return Ok(v);
                        }
                    }
                    StepOutcome::UncaughtExc(e) => {
                        if std::env::var_os("KYLIX_TRACE_EXC").is_some() {
                            let mname = self.modules.get(self.procs[idx].mod_id).map(|m| self.atoms.get(m.name)).unwrap_or("?");
                            eprintln!("[KYLIX_EXC] pid={} mod={} {}:{}", self.procs[idx].pid, mname, self.atoms.get(e.class), kylix_bif::format_term(&e.reason, &self.atoms));
                        }
                        if idx == root_idx {
                            self.exit_process_idx(idx, e.reason.clone());
                            return Err(e);
                        }
                        let reason = self.crash(idx, e);
                        self.exit_process_idx(idx, reason);
                    }
                    StepOutcome::Waiting => {}
                }
            } else {
                // Check if root exited
                if matches!(self.procs[root_idx].state, ProcState::Exited(_)) { return Ok(Term::Atom(self.intern("ok"))); }
                // Find earliest timer deadline
                let sleeper = self.wake_sleepers(Instant::now());
                if !self.idle() { continue; }
                if !list::swept() { list::sweep(); continue; }
                let timer = self.timers.keys().next().map(|k| k.0);
                for x in &mut self.registers { x.fill(Term::Nil); }
                let earliest = timer.into_iter().chain(sleeper).chain(self.inet_deadline()).min();
                // Child exits may have no descriptor to poll.
                let limit = Duration::from_millis(if self.awaiting_child() { 10 } else { 1000 });
                let wait = earliest.map_or(limit, |d| d.saturating_duration_since(Instant::now()).min(limit));
                self.poll_sockets(wait);
            }
        }
    }

    fn resolve_val(&self, proc_idx: usize, mod_id: usize, arg: &Arg) -> Term {
        let p = &self.procs[proc_idx];
        let m = &self.modules[mod_id];
        match arg {
            Arg::X(i) => p.x[*i].clone(),
            Arg::Y(i) => p.y_stack[p.cur_base + *i].clone(),
            Arg::A(0) => Term::Nil,
            Arg::A(idx) => Term::Atom(m.atoms[*idx as usize]),
            Arg::I(n) => Term::Int(*n),
            Arg::BigI(b) => Term::BigInt(b.clone()),
            Arg::U(n) => Term::int(*n as i128),
            Arg::Lit(idx) => m.literals[*idx].clone(),
            _ => Term::Nil,
        }
    }

    /// The value of an operand without copying it; `tmp` holds the immediate ones.
    #[inline(always)]
    fn peek<'a>(&'a self, proc_idx: usize, mod_id: usize, arg: &Arg, tmp: &'a mut Term) -> &'a Term {
        let p = &self.procs[proc_idx];
        match arg {
            Arg::X(i) => &p.x[*i],
            Arg::Y(i) => &p.y_stack[p.cur_base + *i],
            Arg::Lit(i) => &self.modules[mod_id].literals[*i],
            _ => { *tmp = self.resolve_val(proc_idx, mod_id, arg); tmp }
        }
    }

    #[inline(always)]
    fn store_val(&mut self, proc_idx: usize, dst: &Arg, val: Term) {
        let p = &mut self.procs[proc_idx];
        match dst {
            Arg::X(i) => p.x[*i] = val,
            Arg::Y(i) => {
                let slot = p.cur_base + *i;
                p.y_stack[slot] = val;
            }
            _ => {}
        }
    }

    fn unwind_exc(&mut self, proc_idx: usize, mut exc: Exc) -> Option<Exc> {
        let stack_term = self.raw_stack(proc_idx, exc.class, exc.trace);
        exc.trace = Trace::Full(stack_term.clone());
        loop {
            let base = self.procs[proc_idx].cur_base;
            let size = self.procs[proc_idx].cur_size;
            // Scan y(0)..y(size-1) from top of frame upward (exact BEAM order!)
            let mut found: Option<(usize, bool, usize, usize)> = None;
            for i in 0..size {
                if let Term::CatchTag { is_try, mod_id, fail_pc } = self.procs[proc_idx].y_stack[base + i] {
                    found = Some((i, is_try, mod_id as usize, fail_pc as usize));
                    break;
                }
            }
            if let Some((slot, is_try, cmod, cpc)) = found {
                if is_try {
                    self.procs[proc_idx].x[0] = Term::Atom(exc.class);
                    self.procs[proc_idx].x[1] = exc.reason;
                    self.procs[proc_idx].x[2] = stack_term;
                } else {
                    // Legacy catch formatting
                    let exited = |reason| Term::tuple(vec![Term::Atom(atom::EXITED), reason]);
                    let val = match exc.class {
                        atom::THROW => exc.reason,
                        atom::EXIT => exited(exc.reason),
                        _ => exited(Term::tuple(vec![exc.reason, self.cook(&stack_term)])),
                    };
                    self.procs[proc_idx].x[0] = val;
                    self.procs[proc_idx].y_stack[base + slot] = Term::Nil;
                }
                self.procs[proc_idx].mod_id = cmod;
                self.procs[proc_idx].pc = cpc;
                // The interrupted call does not return here any more.
                self.procs[proc_idx].cp = None;
                return None;
            }
            // Pop frame
            if self.procs[proc_idx].pop_frame() {
                self.procs[proc_idx].y_stack.truncate(base);
                if let Some((rmod, rpc)) = self.procs[proc_idx].cp.map(Return::at) {
                    self.procs[proc_idx].mod_id = rmod;
                    self.procs[proc_idx].pc = rpc;
                }
            } else {
                if exc.class != atom::EXIT { exc.trace = Trace::Full(self.cook(&stack_term)); }
                return Some(exc);
            }
        }
    }

    /// The function holding the instruction at `pc` and its source location.
    pub fn code_location(&mut self, mod_id: usize, pc: usize) -> Option<((AtomId, AtomId, usize), Term)> {
        let m = &self.modules[mod_id];
        if m.gone() { return None; }
        let piece = m.piece(pc);
        let f = &m.functions[piece.function as usize];
        // Each line instruction covers what follows it; one precedes func_info.
        let line = m.instructions(piece)[..=pc - piece.start as usize].iter().rev().find(|i| i.op == 153);
        let (lines, files) = m.lines.get_or_init(|| decode_lines(&m.packed[2]).unwrap());
        let line = match line.map(|i| &i.args[0]) { Some(Arg::U(n @ 1..)) => lines.get(n - 1).copied(), _ => None };
        let mfa = (m.name, f.name, f.arity as usize);
        let Some((file, line)) = line else { return Some((mfa, Term::Nil)) };
        // File 0 is the module itself.
        let file = if file == 0 { Term::string(&format!("{}.erl", self.atoms.get(m.name))) } else { Term::string(files.get(file as usize - 1).map_or("", |f| f)) };
        let file = Term::tuple(vec![Term::Atom(self.intern("file")), file]);
        let line = Term::tuple(vec![Term::Atom(self.intern("line")), Term::int(line.into())]);
        Some((mfa, Term::list(vec![file, line])))
    }

    /// Return addresses of a process, innermost first, starting at the current instruction.
    pub fn code_addresses(&self, proc_idx: usize) -> Vec<(usize, usize)> {
        let p = &self.procs[proc_idx];
        let returns = p.cp.into_iter().chain(p.frames.iter().rev().filter_map(|f| f.saved_cp)).map(Return::at);
        // Of a function that calls itself from the same place, only the last call.
        let mut last = (usize::MAX, 0);
        std::iter::once((p.mod_id, p.pc)).chain(returns).filter(|r| std::mem::replace(&mut last, *r) != *r)
            .take(8).map(|(m, pc)| (m, pc.saturating_sub(1))).collect()
    }

    /// What a handler gets for the stack trace, to be raised again or cooked.
    fn raw_stack(&mut self, proc_idx: usize, class: AtomId, start: Trace) -> Term {
        let (start, addresses) = match start {
            Trace::Full(Term::Handle(h)) => match &h.resource {
                Resource::Stack(c, ..) if *c == class => return Term::Handle(h),
                _ => (Trace::Full(self.cook(&Term::Handle(h))), vec![]),
            },
            Trace::Full(t) => (Trace::Full(t), vec![]),
            Trace::Here | Trace::Cause(_) => {
                // function_clause shows the arguments that did not match.
                let p = &self.procs[proc_idx];
                let i = self.modules[p.mod_id].instr(p.pc.saturating_sub(1));
                let args = match (i.op, i.args.get(2)) { (2, Some(Arg::U(arity))) => Some(Term::list(p.x[..*arity].to_vec())), _ => None };
                (Trace::Args(args, None), self.code_addresses(proc_idx))
            }
            other => {
                let mut addresses = self.code_addresses(proc_idx);
                // What was called last has taken the place of its caller.
                if let (Trace::Frame(_), [(m, pc), _, ..]) = (&other, &addresses[..]) {
                    if matches!(self.modules[*m].instr(*pc).op, 8 | 78) { addresses.remove(0); }
                }
                (other, addresses)
            }
        };
        self.make_handle(Resource::Stack(class, start, addresses))
    }

    /// The stack trace as programs see it.
    fn cook(&mut self, raw: &Term) -> Term {
        let Term::Handle(h) = raw else { return raw.clone() };
        let Resource::Stack(_, start, addresses) = &h.resource else { return raw.clone() };
        let (mut trace, mut args, mut info) = (vec![], None, None);
        match start.clone() {
            Trace::Full(t) => return t,
            Trace::Args(a, i) => { args = a; info = i; }
            Trace::Frame(f) => trace.push(f),
            Trace::Here | Trace::Cause(_) => {}
        }
        for &(mod_id, pc) in addresses {
            let Some(((m, f, arity), mut location)) = self.code_location(mod_id, pc) else { continue };
            // The VM's own entry point for spawned BIFs is not part of the program.
            if self.atoms.get(m) == "kylix_boot" && self.atoms.get(f) == "apply" { continue; }
            if let Some(i) = info.take() {
                let mut items = location.to_vec().unwrap_or_default();
                items.push(i);
                location = Term::list(items);
            }
            let arity = args.take().unwrap_or(Term::int(arity as i128));
            trace.push(Term::tuple(vec![Term::Atom(m), Term::Atom(f), arity, location]));
        }
        trace.truncate(8);
        Term::list(trace)
    }

    /// The exit reason of a process that did not catch an exception. As in
    /// ERTS, everything but exit/1 is also reported to the logger.
    fn crash(&mut self, proc_idx: usize, e: Exc) -> Term {
        let reason = match self.atoms.get(e.class) {
            "exit" => return e.reason,
            "throw" => Term::tuple(vec![Term::Atom(self.intern("nocatch")), e.reason]),
            _ => e.reason,
        };
        let trace = if let Trace::Full(t) = e.trace { t } else { Term::Nil };
        let reason = Term::tuple(vec![reason, trace]);
        let pid = Term::Pid(self.procs[proc_idx].pid);
        self.report(proc_idx, "Error in process ~p with exit value:~n~p~n", vec![pid, reason.clone()]);
        reason
    }

    /// An error of the VM itself, for the logger.
    pub fn report(&mut self, proc_idx: usize, format: &str, args: Vec<Term>) {
        let atom = |vm: &mut Vm, name: &str| Term::Atom(vm.intern(name));
        let logger = match self.system_logger.clone() { Some(Term::Atom(_)) | None => atom(self, "logger"), Some(pid) => pid };
        if matches!(&self.system_logger, Some(Term::Atom(a)) if self.atoms.get(*a) == "undefined") { return; }
        let pid = Term::Pid(self.procs[proc_idx].pid);
        let time = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_micros() as i128);
        let error_logger = [(atom(self, "emulator"), atom(self, "true")), (atom(self, "tag"), atom(self, "error"))];
        let map = |items: Vec<(Term, Term)>| Term::Map(Rc::new(items.into_iter().map(|(k, v)| (OrdTerm(k), v)).collect()));
        let meta = map(vec![
            (atom(self, "gl"), Term::Pid(self.procs[proc_idx].group_leader)),
            (atom(self, "pid"), pid),
            (atom(self, "time"), Term::int(time)),
            (atom(self, "error_logger"), map(error_logger.into())),
        ]);
        let event = vec![
            atom(self, "log"), atom(self, "error"), Term::string(format), Term::list(args), meta,
        ];
        let _ = self.send_msg(&logger, Term::tuple(event));
    }

    // ========================================================================
    // 6. Core BEAM Bytecode Interpreter Loop
    // ========================================================================

    /// A turn of a process, in parts that end when it is time to see what runs: this counts from one process to the
    /// next, for those with short turns to be seen too.
    fn step_proc(&mut self, idx: usize, mut turn: usize) -> StepOutcome {
        if !self.fibers.is_empty() && self.fibers.iter().any(|f| f.idx == idx) {
            match self.go_on(idx) {
                None => return StepOutcome::Yield,
                Some(Ok(v)) => self.procs[idx].x[0] = v,
                Some(Err(e)) => if let Some(uncaught) = self.unwind_exc(idx, e) { return StepOutcome::UncaughtExc(uncaught); },
            }
        }
        loop {
            let part = turn.min(self.jit.wait);
            let mut budget = part;
            self.part = part;
            let out = self.step_part(idx, &mut budget);
            self.done = 0;
            turn -= part - budget;
            self.reductions += (part - budget) as u64;
            self.procs[idx].reductions += (part - budget) as u64;
            self.jit.wait -= part - budget;
            if self.jit.wait == 0 { self.jit.wait = self.jit.next(); }
            // One that stopped in a native function, which is then the last, goes on with it in the next turn.
            let stopped = self.fibers.last().is_some_and(|f| f.idx == idx);
            if budget > 0 || turn == 0 || stopped || !matches!((&out, &self.procs[idx].state), (StepOutcome::Yield, ProcState::Runnable)) { return out; }
        }
    }

    fn step_part(&mut self, proc_idx: usize, budget: &mut usize) -> StepOutcome {
        // The function of the last instruction done here.
        let (mut mod_id, mut start, mut code): (usize, usize, Rc<[Instr]>) = (usize::MAX, 0, [].into());
        while *budget > 0 {
            if self.halted.is_some() {
                return StepOutcome::Done(Term::Atom(self.intern("ok")));
            }
            if std::mem::take(&mut self.pause) { return StepOutcome::Yield; }
            match self.run_compact(proc_idx, budget) {
                Stop::Slow | Stop::At => {}
                Stop::Yield => break,
                Stop::Done => return StepOutcome::Done(self.procs[proc_idx].x[0].clone()),
            }
            self.done = self.part - *budget;
            let pc = self.procs[proc_idx].pc;
            if self.procs[proc_idx].mod_id != mod_id || pc.wrapping_sub(start) >= code.len() {
                mod_id = self.procs[proc_idx].mod_id;
                let module = &self.modules[mod_id];
                let piece = module.piece(pc);
                (start, code) = (piece.start as usize, module.instructions(piece).clone());
            }
            let instr = &code[pc - start];
            self.procs[proc_idx].pc = pc + 1;

            macro_rules! jump_lbl {
                ($lbl_arg:expr) => {{
                    if let Arg::F(lbl) = $lbl_arg {
                        if lbl > 0 {
                            self.procs[proc_idx].pc = self.entry(mod_id, lbl);
                        }
                    }
                }};
            }

            // Jump to the fail label unless operand 1 matches.
            macro_rules! test {
                ($pat:pat $(if $guard:expr)?) => {
                    if !matches!(self.peek(proc_idx, mod_id, &instr.args[1], &mut Term::Nil), $pat $(if $guard)?) { jump_lbl!(instr.args[0]); }
                };
            }

            macro_rules! raise_now {
                ($exc:expr) => {{
                    let e = $exc;
                    if let Some(uncaught) = self.unwind_exc(proc_idx, e) {
                        return StepOutcome::UncaughtExc(uncaught);
                    }
                    continue;
                }};
            }

            macro_rules! call {
                ($call:expr) => {
                    match $call {
                        Ok(None) => {}
                        Ok(Some(out)) => return out,
                        Err(e) => raise_now!(e),
                    }
                };
            }

            match instr.op {
                // label, line, executable_line, debug_line, on_load, nif_start, test_heap, recv_marker_* (see `Process::mark`)
                1 | 16 | 149 | 153 | 173..=175 | 179 | 183 | 184 => {}
                // recv_marker_use Reference
                176 => {
                    let r = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let p = &mut self.procs[proc_idx];
                    if r.ref_id() == Some(p.mark.0) { p.recv_pos = p.mark.1; }
                }
                // func_info -> function_clause exception!
                2 => {
                    raise_now!(self.make_error("function_clause"));
                }
                // int_code_end
                3 => {
                    return StepOutcome::Done(self.procs[proc_idx].x[0].clone());
                }
                OP_NIF => {
                    let (Arg::U(lib), Arg::U(i), Arg::U(arity)) = (&instr.args[0], &instr.args[1], &instr.args[2]) else { unreachable!() };
                    let pid = self.procs[proc_idx].pid;
                    let start = Instant::now();
                    let (args, result) = match if self.aside.is_empty() { None } else { self.aside.remove(&pid) } {
                        None => {
                            let args = self.procs[proc_idx].x[..*arity].to_vec();
                            let result = NIF_LIBS[*lib].2(self, pid, *i, &args);
                            (args, result)
                        }
                        Some((args, Some(answer))) => (args, answer(self)),
                        // Only a message woke it.
                        Some(wait) => {
                            self.aside.insert(pid, wait);
                            self.procs[proc_idx].pc = pc;
                            return self.sleep(proc_idx, None);
                        }
                    };
                    // It pays for its time: many calls of 40 us in a turn would make the others wait. A turn is about 1 ms of them.
                    *budget = budget.saturating_sub((start.elapsed().as_nanos() / 250) as usize);
                    // The answer may ask for one more part.
                    if let Some(work) = self.slow.take() {
                        self.calls.run(pid, work);
                        self.aside.insert(pid, (args, None));
                        self.procs[proc_idx].pc = pc;
                        return self.sleep(proc_idx, None);
                    }
                    match result {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(mut e) => { e.trace = Trace::Args(Some(Term::list(args)), None); raise_now!(e) }
                    }
                    if let Some(out) = self.do_return(proc_idx) { return out; }
                }
                OP_BIF => {
                    let Arg::U(import) = instr.args[0] else { unreachable!() };
                    let (m, f, arity) = self.modules[mod_id].imports[import];
                    let args = self.procs[proc_idx].x[..arity].to_vec();
                    // Those that `call_export` does itself.
                    if m == atom::ERLANG && matches!((self.atoms.get(f), arity), ("error" | "exit" | "throw", 1) | ("hibernate" | "apply", _)) {
                        call!(self.call_export(proc_idx, m, f, args, Tail::Only));
                        continue;
                    }
                    self.may_stop = true;
                    let result = kylix_bif::try_bif(self, proc_idx, m, f, &args).unwrap_or_else(|| Err(self.make_error("undef")));
                    self.may_stop = false;
                    if self.began { call!(self.began(proc_idx, (m, f), args, Tail::Only)); continue; }
                    match result {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(e) => raise_now!(self.bif_error(m, f, &args, e)),
                    }
                    if let Some(out) = self.do_return(proc_idx) { return out; }
                }
                // call Arity Label
                4 => {
                    *budget = budget.saturating_sub(1);
                    let ret_pc = self.procs[proc_idx].pc;
                    self.procs[proc_idx].cp = Return::to(mod_id, ret_pc);
                    jump_lbl!(instr.args[1]);
                }
                // call_last Arity Label Deallocate
                5 => {
                    *budget = budget.saturating_sub(1);
                    if let Arg::U(dealloc) = instr.args[2] {
                        self.do_deallocate(proc_idx, dealloc);
                    }
                    jump_lbl!(instr.args[1]);
                }
                // call_only Arity Label
                6 => {
                    *budget = budget.saturating_sub(1);
                    jump_lbl!(instr.args[1]);
                }
                // call_ext Arity ExtFunc / call_ext_last .. Deallocate / call_ext_only
                7 | 8 | 78 => {
                    *budget = budget.saturating_sub(1);
                    let (Arg::U(arity), Arg::U(import)) = (&instr.args[0], &instr.args[1]) else { unreachable!() };
                    let (m, f, _) = self.modules[mod_id].imports[*import];
                    let tail = match instr.args.get(2) { Some(Arg::U(n)) => Tail::Last(*n), _ if instr.op == 78 => Tail::Only, _ => Tail::No };
                    if !kylix_bif::is_native(self, m, f, *arity) {
                        // The arguments are already in place.
                        if let Some((id, label)) = self.resolve_export(m, f, *arity) {
                            let entry = self.entry(id, label);
                            self.enter(proc_idx, id, entry, vec![], tail);
                            continue;
                        }
                    }
                    let args = self.procs[proc_idx].x[..*arity].to_vec();
                    call!(self.call_export(proc_idx, m, f, args, tail));
                }
                // bif0 Bif Dst / bif1..3 Fail Bif Args Dst / gc_bif1..3 Fail Live Bif Args Dst
                9 | 10 | 11 | 185 | 124 | 125 | 152 => {
                    let at = match instr.op { 9 => 0, 10 | 11 | 185 => 1, _ => 2 };
                    let Arg::U(import) = instr.args[at] else { unreachable!() };
                    let (m, f, arity) = self.modules[mod_id].imports[import];
                    let (src, dst) = (&instr.args[at + 1..at + 1 + arity], &instr.args[at + 1 + arity]);
                    let (mut a, mut b) = (Term::Nil, Term::Nil);
                    let fast = match src {
                        _ if m != atom::ERLANG => None,
                        [x] => kylix_bif::guard_bif1(f, self.peek(proc_idx, mod_id, x, &mut a)),
                        [x, y] => kylix_bif::guard_bif2(f, self.peek(proc_idx, mod_id, x, &mut a), self.peek(proc_idx, mod_id, y, &mut b)),
                        _ => None,
                    };
                    if let Some(v) = fast { self.store_val(proc_idx, dst, v); continue; }
                    let args: Vec<Term> = src.iter().map(|a| self.resolve_val(proc_idx, mod_id, a)).collect();
                    let result = kylix_bif::try_bif(self, proc_idx, m, f, &args).unwrap_or_else(|| Err(self.make_error("undef")));
                    match (result, &instr.args[0]) {
                        (Ok(v), _) => self.store_val(proc_idx, dst, v),
                        (Err(_), Arg::F(fail)) if *fail > 0 => jump_lbl!(Arg::F(*fail)),
                        (Err(e), _) => raise_now!(self.bif_error(m, f, &args, e)),
                    }
                }
                // allocate / allocate_heap
                12 | 13 => {
                    let need = match instr.args[0] { Arg::U(n) => n, _ => 0 };
                    let p = &mut self.procs[proc_idx];
                    p.push_frame(need);
                    p.y_stack.resize(p.cur_base + need, Term::Nil);
                }
                // init_yregs List
                172 => {
                    if let Arg::List(ys) = &instr.args[0] {
                        for y in ys.iter() {
                            self.store_val(proc_idx, y, Term::Nil);
                        }
                    }
                }
                // trim N Remaining
                136 => {
                    let n = match instr.args[0] { Arg::U(k) => k, _ => 0 };
                    let p = &mut self.procs[proc_idx];
                    let rem = p.cur_size.saturating_sub(n);
                    for i in 0..rem {
                        p.y_stack[p.cur_base + i] = p.y_stack[p.cur_base + i + n].clone();
                    }
                    p.cur_size = rem;
                    p.y_stack.truncate(p.cur_base + rem);
                }
                // deallocate N
                18 => {
                    let n = match instr.args[0] { Arg::U(k) => k, _ => 0 };
                    self.do_deallocate(proc_idx, n);
                }
                // return
                19 => {
                    if let Some(out) = self.do_return(proc_idx) {
                        return out;
                    }
                }
                // send
                20 => {
                    let dest = self.procs[proc_idx].x[0].clone();
                    let msg = self.procs[proc_idx].x[1].clone();
                    match self.send_msg(&dest, msg.clone()) {
                        Ok(v) => self.procs[proc_idx].x[0] = v,
                        Err(e) => { let (m, f) = (self.intern("erlang"), self.intern("send")); raise_now!(self.bif_error(m, f, &[dest, msg], e)) }
                    }
                }
                // loop_rec Fail Dst
                23 => {
                    let p = &mut self.procs[proc_idx];
                    if p.recv_pos < p.mailbox.len() {
                        let msg = p.mailbox[p.recv_pos].clone();
                        self.store_val(proc_idx, &instr.args[1], msg);
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // remove_message
                21 => {
                    let p = &mut self.procs[proc_idx];
                    p.accept(p.recv_pos);
                    p.recv_pos = 0;
                    p.recv_deadline = None;
                }
                // loop_rec_end Label
                24 => {
                    self.procs[proc_idx].recv_pos += 1;
                    *budget = budget.saturating_sub(1);
                    jump_lbl!(instr.args[0]);
                }
                // wait Label
                25 => {
                    jump_lbl!(instr.args[0]);
                    return self.sleep(proc_idx, None);
                }
                // wait_timeout Label Time
                26 => {
                    let t_val = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                                        match t_val {
                        Term::Atom(atom::INFINITY) => {
                            jump_lbl!(instr.args[0]);
                            return self.sleep(proc_idx, None);
                        }
                        Term::Int(0) => {
                            self.procs[proc_idx].recv_deadline = None;
                        }
                        Term::Int(ms) if ms > 0 && ms <= u32::MAX as i64 => {
                            let now = Instant::now();
                            let dl = match self.procs[proc_idx].recv_deadline {
                                Some(d) => d,
                                None => {
                                    let d = now + Duration::from_millis(ms as u64);
                                    self.procs[proc_idx].recv_deadline = Some(d);
                                    d
                                }
                            };
                            if now >= dl {
                                self.procs[proc_idx].recv_deadline = None;
                            } else {
                                jump_lbl!(instr.args[0]);
                                return self.sleep(proc_idx, Some(dl));
                            }
                        }
                        _ => raise_now!(self.make_error("timeout_value")),
                    }
                }
                // timeout
                22 => {
                    self.procs[proc_idx].recv_pos = 0;
                    self.procs[proc_idx].recv_deadline = None;
                    self.procs[proc_idx].state = ProcState::Runnable;
                }
                // Comparisons: is_lt(39), is_ge(40), is_eq(41), is_ne(42), is_eq_exact(43), is_ne_exact(44)
                39..=44 => {
                    let (mut a, mut b) = (Term::Nil, Term::Nil);
                    let (a, b) = (self.peek(proc_idx, mod_id, &instr.args[1], &mut a), self.peek(proc_idx, mod_id, &instr.args[2], &mut b));
                    let pass = match instr.op {
                        39 => term_cmp(a, b, false) == Ordering::Less,
                        40 => term_cmp(a, b, false) != Ordering::Less,
                        41 => term_eq_arith(a, b),
                        42 => !term_eq_arith(a, b),
                        43 => term_eq_exact(a, b),
                        44 => !term_eq_exact(a, b),
                        _ => false,
                    };
                    if !pass { jump_lbl!(instr.args[0]); }
                }
                // Type tests 45..=57, 77, 114, 115, 129, 156
                45 => test!(Term::Int(_) | Term::BigInt(_)),
                46 => test!(Term::Float(_)),
                47 => test!(Term::Int(_) | Term::BigInt(_) | Term::Float(_)),
                48 => test!(Term::Atom(_)),
                49 => test!(Term::Pid(_)),
                50 => test!(Term::Ref(_) | Term::Handle(_)),
                51 => test!(Term::Port(_)),
                52 => test!(Term::Nil),
                53 => test!(Term::Bin(b) if b.bit_len() % 8 == 0),
                55 => test!(Term::Nil | Term::Cons(_)),
                56 => test!(Term::Cons(_)),
                57 => test!(Term::Tuple(_)),
                // test_arity Fail Reg Arity
                58 => {
                    let ar = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    test!(Term::Tuple(v) if v.len() == ar)
                }
                // select_val Arg Fail List
                59 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let mut matched = false;
                    if let Arg::List(items) = &instr.args[2] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            if term_eq_exact(&v, self.peek(proc_idx, mod_id, &items[i], &mut Term::Nil)) {
                                jump_lbl!(items[i + 1]);
                                matched = true;
                                break;
                            }
                            i += 2;
                        }
                    }
                    if !matched { jump_lbl!(instr.args[1]); }
                }
                // select_tuple_arity Tuple Fail List
                60 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let mut matched = false;
                    if let Term::Tuple(elems) = v {
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                if let Arg::U(ar) = items[i] {
                                    if ar == elems.len() {
                                        jump_lbl!(items[i + 1]);
                                        matched = true;
                                        break;
                                    }
                                }
                                i += 2;
                            }
                        }
                    }
                    if !matched { jump_lbl!(instr.args[1]); }
                }
                // jump Label
                61 => { jump_lbl!(instr.args[0]); }
                // catch Reg Fail
                62 => {
                    let fail_pc = match instr.args[1] {
                        Arg::F(lbl) => self.entry(mod_id, lbl),
                        _ => 0,
                    };
                    self.store_val(proc_idx, &instr.args[0], Term::CatchTag { is_try: false, mod_id: mod_id as u32, fail_pc: fail_pc as u32 });
                }
                // catch_end Reg
                63 => {
                    self.store_val(proc_idx, &instr.args[0], Term::Nil);
                }
                // move Src Dst
                64 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    self.store_val(proc_idx, &instr.args[1], v);
                }
                // get_list Src Head Tail
                65 => {
                    if let Term::Cons(pair) = self.peek(proc_idx, mod_id, &instr.args[0], &mut Term::Nil) {
                        let (h, t) = (pair.head(), pair.tail());
                        self.store_val(proc_idx, &instr.args[1], h);
                        self.store_val(proc_idx, &instr.args[2], t);
                    }
                }
                // get_tuple_element Src Idx Dst
                66 => {
                    let idx = match instr.args[1] { Arg::U(i) => i, _ => 0 };
                    if let Term::Tuple(v) = self.peek(proc_idx, mod_id, &instr.args[0], &mut Term::Nil) {
                        let v = v[idx].clone();
                        self.store_val(proc_idx, &instr.args[2], v);
                    }
                }
                // set_tuple_element Val Tuple Idx: only on the tuple that setelement/3 just made
                67 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let Arg::U(idx) = instr.args[2] else { unreachable!() };
                    let Term::Tuple(t) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) else { unreachable!() };
                    let mut t = t.to_vec();
                    t[idx] = v;
                    self.store_val(proc_idx, &instr.args[1], Term::tuple(t));
                }
                // put_list H T Dst
                69 => {
                    let h = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let t = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    self.store_val(proc_idx, &instr.args[2], Term::cons(h, t));
                }
                // badmatch Val
                72 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("badmatch", v));
                }
                // if_end
                73 => { raise_now!(self.make_error("if_clause")); }
                // case_end Val
                74 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("case_clause", v));
                }
                // call_fun Arity / call_fun2 Tag Arity Func
                75 | 178 => {
                    *budget = budget.saturating_sub(1);
                    let Arg::U(arity) = instr.args[(instr.op == 178) as usize] else { unreachable!() };
                    let args = self.procs[proc_idx].x[..arity].to_vec();
                    let fun = if instr.op == 178 { self.resolve_val(proc_idx, mod_id, &instr.args[2]) } else { self.procs[proc_idx].x[arity].clone() };
                    // As in the OTP loader, a call right before returning is a tail call.
                    let tail = match (code[pc - start + 1].op, &code[pc - start + 1].args[..]) {
                        (19, _) => Tail::Only,
                        (18, [Arg::U(n)]) if code[pc - start + 2].op == 19 => Tail::Last(*n),
                        _ => Tail::No,
                    };
                    call!(self.call_fun(proc_idx, &fun, args, tail));
                }
                // is_function Fail Reg
                77 => test!(Term::Fun(_)),
                // is_boolean Fail Reg
                114 => {
                    test!(Term::Atom(atom::TRUE | atom::FALSE))
                }
                // is_function2 Fail Reg Arity
                115 => {
                    let want = match self.resolve_val(proc_idx, mod_id, &instr.args[2]) { Term::Int(n) => n as usize, _ => usize::MAX };
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Fun(fv) => {
                            if fv.arity() != want { jump_lbl!(instr.args[0]); }
                        }
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // is_bitstr Fail Reg
                129 => test!(Term::Bin(_)),
                // Floating point ops 96..=102
                96 | 97 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    if let Some(fv) = v.as_f64() {
                        self.store_val(proc_idx, &instr.args[1], Term::Float(fv));
                    } else {
                        raise_now!(self.make_error("badarith"));
                    }
                }
                98..=101 => {
                    let a = self.resolve_val(proc_idx, mod_id, &instr.args[1]).as_f64().unwrap_or(f64::NAN);
                    let b = self.resolve_val(proc_idx, mod_id, &instr.args[2]).as_f64().unwrap_or(f64::NAN);
                    let r = match instr.op { 98 => a + b, 99 => a - b, 100 => a * b, _ => a / b };
                    if !r.is_finite() { raise_now!(self.make_error("badarith")); }
                    self.store_val(proc_idx, &instr.args[3], Term::Float(r));
                }
                102 => {
                    let a = self.resolve_val(proc_idx, mod_id, &instr.args[1]).as_f64().unwrap_or(f64::NAN);
                    self.store_val(proc_idx, &instr.args[2], Term::Float(-a));
                }
                // try Reg Fail
                104 => {
                    let fail_pc = match instr.args[1] {
                        Arg::F(lbl) => self.entry(mod_id, lbl),
                        _ => 0,
                    };
                    self.store_val(proc_idx, &instr.args[0], Term::CatchTag { is_try: true, mod_id: mod_id as u32, fail_pc: fail_pc as u32 });
                }
                // try_end / try_case Reg
                105 | 106 => {
                    self.store_val(proc_idx, &instr.args[0], Term::Nil);
                }
                // try_case_end Val
                107 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("try_clause", v));
                }
                // raise Stack Reason
                108 => {
                    let reason = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let stack = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let class = match &stack {
                        Term::Handle(h) => match h.resource { Resource::Stack(class, ..) => class, _ => atom::ERROR },
                        _ => atom::ERROR,
                    };
                    raise_now!(Exc { class, reason, trace: Trace::Full(stack) });
                }
                // apply Arity / apply_last Arity Dealloc
                112 | 113 => {
                    *budget = budget.saturating_sub(1);
                    let Arg::U(arity) = instr.args[0] else { unreachable!() };
                    let args = self.procs[proc_idx].x[..arity].to_vec();
                    let tail = match instr.args.get(1) { Some(Arg::U(n)) => Tail::Last(*n), _ => Tail::No };
                    let p = &self.procs[proc_idx];
                    let (Term::Atom(m), Term::Atom(f)) = (&p.x[arity], &p.x[arity + 1]) else {
                        let call = [p.x[arity].clone(), p.x[arity + 1].clone(), Term::list(args)];
                        let (e, m, f) = (self.make_error("badarg"), self.intern("erlang"), self.intern("apply"));
                        raise_now!(self.bif_error(m, f, &call, e));
                    };
                    let (m, f) = (*m, *f);
                    call!(self.call_export(proc_idx, m, f, args, tail));
                }
                // Maps: put_map_assoc(154), put_map_exact(155), is_map(156), has_map_fields(157), get_map_elements(158)
                154 | 155 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let exact = instr.op == 155;
                    let mut m = match src {
                        Term::Map(map) => (*map).clone(),
                        other => {
                            if let Arg::F(0) = instr.args[0] {
                                raise_now!(self.make_error_tuple("badmap", other));
                            }
                            jump_lbl!(instr.args[0]);
                            continue;
                        }
                    };
                    let mut failed = None;
                    if let Arg::List(items) = &instr.args[4] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            let k = self.resolve_val(proc_idx, mod_id, &items[i]);
                            let v = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                            let ok = OrdTerm(k.clone());
                            if exact && !m.contains_key(&ok) {
                                failed = Some(k);
                                break;
                            }
                            m.insert(ok, v);
                            i += 2;
                        }
                    }
                    if let Some(bad_k) = failed {
                        if let Arg::F(0) = instr.args[0] {
                            raise_now!(self.make_error_tuple("badkey", bad_k));
                        }
                        jump_lbl!(instr.args[0]);
                    } else {
                        self.store_val(proc_idx, &instr.args[2], Term::Map(Rc::new(m)));
                    }
                }
                156 => test!(Term::Map(_)),
                157 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    if let Term::Map(map) = src {
                        ok = true;
                        if let Arg::List(keys) = &instr.args[2] {
                            for ka in keys.iter() {
                                let k = self.resolve_val(proc_idx, mod_id, ka);
                                if !map.contains_key(&OrdTerm(k)) { ok = false; break; }
                            }
                        }
                    }
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                158 => {
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    let mut extracted = Vec::new();
                    if let Term::Map(map) = src {
                        ok = true;
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                let k = self.resolve_val(proc_idx, mod_id, &items[i]);
                                if let Some(val) = map.get(&OrdTerm(k)) {
                                    extracted.push((items[i + 1].clone(), val.clone()));
                                } else {
                                    ok = false;
                                    break;
                                }
                                i += 2;
                            }
                        }
                    }
                    if ok {
                        for (dst, val) in extracted {
                            self.store_val(proc_idx, &dst, val);
                        }
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // is_tagged_tuple Fail Reg Arity Atom
                159 => {
                    let ar = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let tag = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Tuple(v) if v.len() == ar && term_eq_exact(&v[0], &tag) => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // build_stacktrace
                160 => {
                    let raw = std::mem::replace(&mut self.procs[proc_idx].x[0], Term::Nil);
                    self.procs[proc_idx].x[0] = self.cook(&raw);
                }
                // raw_raise
                161 => {
                    let class = match self.procs[proc_idx].x[0] {
                        Term::Atom(a) => a,
                        _ => self.intern("error"),
                    };
                    let reason = self.procs[proc_idx].x[1].clone();
                    let trace = Trace::Full(self.procs[proc_idx].x[2].clone());
                    raise_now!(Exc { class, reason, trace });
                }
                // get_hd / get_tl
                162 => {
                    if let Term::Cons(pair) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        self.store_val(proc_idx, &instr.args[1], pair.head());
                    }
                }
                163 => {
                    if let Term::Cons(pair) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        self.store_val(proc_idx, &instr.args[1], pair.tail());
                    }
                }
                // put_tuple2 Dst List
                164 => {
                    let mut elems = Vec::new();
                    if let Arg::List(items) = &instr.args[1] {
                        for item in items.iter() {
                            elems.push(self.resolve_val(proc_idx, mod_id, item));
                        }
                    }
                    self.store_val(proc_idx, &instr.args[0], Term::tuple(elems));
                }
                // swap R1 R2
                169 => {
                    let v1 = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    let v2 = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    self.store_val(proc_idx, &instr.args[0], v2);
                    self.store_val(proc_idx, &instr.args[1], v1);
                }
                // make_fun3 FunIdx Dst EnvList
                171 => {
                    let fun_idx = match instr.args[0] { Arg::U(i) => i, _ => 0 };
                    let fe = self.modules[mod_id].lambdas[fun_idx].clone();
                    let mut env = Vec::new();
                    if let Arg::List(items) = &instr.args[2] {
                        for item in items.iter() {
                            env.push(self.resolve_val(proc_idx, mod_id, item));
                        }
                    }
                    let user_arity = fe.arity.saturating_sub(fe.num_free);
                    let fv = FunVal::Local {
                        module: self.modules[mod_id].name,
                        code: mod_id,
                        entry_label: fe.label,
                        arity: user_arity,
                        env,
                    };
                    self.store_val(proc_idx, &instr.args[1], Term::Fun(Rc::new(fv)));
                }
                // badrecord Val
                180 => {
                    let v = self.resolve_val(proc_idx, mod_id, &instr.args[0]);
                    raise_now!(self.make_error_tuple("badrecord", v));
                }
                // update_record Hint Size Src Dst Updates=[Idx1Based, Val, ...]
                181 => {
                    if let Term::Tuple(v) = self.resolve_val(proc_idx, mod_id, &instr.args[2]) {
                        let mut nv = v.to_vec();
                        if let Arg::List(items) = &instr.args[4] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                let idx = match items[i] { Arg::U(k) => k - 1, _ => 0 };
                                let val = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                                nv[idx] = val;
                                i += 2;
                            }
                        }
                        self.store_val(proc_idx, &instr.args[3], Term::tuple(nv));
                    }
                }
                // ============================================================
                // Binary / Bitstring Creation & Matching
                // ============================================================
                // bs_create_bin Fail Alloc Live Unit Dst OpList
                177 => {
                    let segments = Segment::all(&self.modules[mod_id], &instr.args[5]).unwrap_or_default();
                    match self.exec_bs_create_bin(proc_idx, mod_id, &segments) {
                        Ok(bin) => self.store_val(proc_idx, &instr.args[4], Term::Bin(bin)),
                        Err(e) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                    }
                }
                // bs_start_match3 / bs_start_match4 Fail Bin Live Dst
                166 | 170 => {
                    match self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        Term::Bin(b) => {
                            let ctx = Term::MatchCtx(Rc::new(RefCell::new(BinMatchCtx { bin: b, bit_pos: 0 })));
                            self.store_val(proc_idx, &instr.args[3], ctx);
                        }
                        Term::MatchCtx(c) => {
                            self.store_val(proc_idx, &instr.args[3], Term::MatchCtx(c));
                        }
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // bs_get_position Ctx Dst Live
                167 => {
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        let pos = c.borrow().bit_pos as i128;
                        self.store_val(proc_idx, &instr.args[1], Term::int(pos));
                    }
                }
                // bs_set_position Ctx Pos
                168 => {
                    let pos = match self.resolve_val(proc_idx, mod_id, &instr.args[1]) { Term::Int(n) => n as usize, _ => 0 };
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        c.borrow_mut().bit_pos = pos;
                    }
                }
                // bs_get_tail Ctx Dst Live
                165 => {
                    if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[0]) {
                        let b = c.borrow();
                        let rem = b.bin.bit_len().saturating_sub(b.bit_pos);
                        let sub = b.bin.part(b.bit_pos, rem);
                        drop(b);
                        self.store_val(proc_idx, &instr.args[1], Term::Bin(sub));
                    }
                }
                // bs_test_tail2 Fail Ctx Bits
                121 => {
                    let want = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let ok = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let b = c.borrow();
                        b.bin.bit_len().saturating_sub(b.bit_pos) == want
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_test_unit Fail Ctx Unit
                131 => {
                    let Arg::U(unit) = instr.args[2] else { unreachable!() };
                    let ok = matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::MatchCtx(c) if {
                        let b = c.borrow();
                        (b.bin.bit_len() - b.bit_pos) % unit == 0
                    });
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_init_writable: the size in x0 is a hint
                133 => self.procs[proc_idx].x[0] = Term::Bin(BinVal::from_bytes(vec![])),
                // bs_match_string Fail Ctx Bits StrOffset
                132 => {
                    let bits = match instr.args[2] { Arg::U(n) => n, _ => 0 };
                    let off = match instr.args[3] { Arg::U(n) => n, _ => 0 };
                    let ok = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let mut b = c.borrow_mut();
                        if b.bit_pos + bits <= b.bin.bit_len() {
                            let str_bytes = &self.modules[mod_id].strings[off..];
                            let mut eq = true;
                            for i in 0..bits {
                                let got = b.bin.get_bit(b.bit_pos + i);
                                let exp = ((str_bytes[i / 8] >> (7 - (i % 8))) & 1) != 0;
                                if got != exp { eq = false; break; }
                            }
                            if eq { b.bit_pos += bits; }
                            eq
                        } else { false }
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_get_integer2(117) / bs_get_float2(118) / bs_get_binary2(119): Fail Ctx Live Size Unit Flags Dst
                117 | 118 | 119 => {
                    let sz_term = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let unit = match instr.args[4] { Arg::U(u) => u, _ => 1 };
                    let flags = match instr.args[5] { Arg::U(f) => f, _ => 0 };
                    let little = (flags & 0x02) != 0 || (flags & 0x10) != 0;
                    let signed = (flags & 0x04) != 0;
                    let all_a = self.intern("all");
                    let ctx_term = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let res: Option<Term> = if let Term::MatchCtx(c) = ctx_term {
                        let mut b = c.borrow_mut();
                        let total_bits = match sz_term {
                            Term::Atom(a) if a == all_a => {
                                let rem = b.bin.bit_len() - b.bit_pos;
                                if unit > 0 && rem % unit == 0 { Some(rem) } else { None }
                            }
                            Term::Int(n) if n >= 0 => Some((n as usize) * unit),
                            _ => None,
                        };
                        match total_bits {
                            Some(nbits) if b.bit_pos + nbits <= b.bin.bit_len() => {
                                let out = match instr.op {
                                    117 => bs_read_int(&b.bin, b.bit_pos, nbits, little, signed),
                                    118 => bs_read_float(&b.bin, b.bit_pos, nbits, little),
                                    _ => Some(Term::Bin(b.bin.part(b.bit_pos, nbits))),
                                };
                                if out.is_some() { b.bit_pos += nbits; }
                                out
                            }
                            _ => None,
                        }
                    } else { None };
                    if let Some(v) = res {
                        self.store_val(proc_idx, &instr.args[6], v);
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // bs_skip_bits2 Fail Ctx Size Unit Flags
                120 => {
                    let sz_term = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let unit = match instr.args[3] { Arg::U(u) => u, _ => 1 };
                    let ok = if let (Term::MatchCtx(c), Term::Int(n)) = (self.resolve_val(proc_idx, mod_id, &instr.args[1]), sz_term) {
                        if n >= 0 {
                            let nbits = (n as usize) * unit;
                            let mut b = c.borrow_mut();
                            if b.bit_pos + nbits <= b.bin.bit_len() { b.bit_pos += nbits; true } else { false }
                        } else { false }
                    } else { false };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // bs_get_utf8(138) / bs_get_utf16(140) / bs_get_utf32(142): Fail Ctx Live Flags Dst; bs_skip_*, the next ones, have no Dst
                138..=143 => {
                    let flags = match instr.args[3] { Arg::U(f) => f, _ => 0 };
                    let little = (flags & 0x02) != 0 || (flags & 0x10) != 0;
                    let res = if let Term::MatchCtx(c) = self.resolve_val(proc_idx, mod_id, &instr.args[1]) {
                        let mut b = c.borrow_mut();
                        match instr.op {
                            138 | 139 => bs_read_utf8(&mut b),
                            140 | 141 => bs_read_utf16(&mut b, little),
                            _ => bs_read_utf32(&mut b, little),
                        }
                    } else { None };
                    if let Some(cp) = res {
                        if let Some(dst) = instr.args.get(4) { self.store_val(proc_idx, dst, Term::int(cp as i128)); }
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // bs_match Fail Ctx List (OTP 26+ fused match)
                182 => {
                    if !self.exec_bs_match(proc_idx, mod_id, &instr.args[1], &instr.args[2]) {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // ============================================================
                // OTP 29 Native Records (EEP-79): opcodes 186..=191
                // ============================================================
                // is_any_native_record Fail Reg
                186 => {
                    if !matches!(self.resolve_val(proc_idx, mod_id, &instr.args[1]), Term::NativeRec(_)) {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // is_native_record Fail Rec Mod Name
                187 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let m = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let n = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    match (rec, m, n) {
                        (Term::NativeRec(r), Term::Atom(ma), Term::Atom(na)) if r.module == ma && r.name == na => {}
                        _ => jump_lbl!(instr.args[0]),
                    }
                }
                // get_record_elements Fail Rec List=[Field, Dst, ...]
                188 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let mut ok = false;
                    let mut out = Vec::new();
                    if let Term::NativeRec(r) = rec {
                        ok = true;
                        if let Arg::List(items) = &instr.args[2] {
                            let mut i = 0;
                            while i + 1 < items.len() {
                                if let Term::Atom(fa) = self.resolve_val(proc_idx, mod_id, &items[i]) {
                                    if let Some(v) = r.fields.get(&fa) {
                                        out.push((items[i + 1].clone(), v.clone()));
                                    } else { ok = false; break; }
                                } else { ok = false; break; }
                                i += 2;
                            }
                        }
                    }
                    if ok {
                        for (dst, v) in out { self.store_val(proc_idx, &dst, v); }
                    } else {
                        jump_lbl!(instr.args[0]);
                    }
                }
                // put_record Fail Id Src Dst Live Updates=[Field, Val, ...]
                189 => {
                    let id_term = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let src = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let mut updates = Vec::new();
                    if let Arg::List(items) = &instr.args[5] {
                        let mut i = 0;
                        while i + 1 < items.len() {
                            if let Term::Atom(fa) = self.resolve_val(proc_idx, mod_id, &items[i]) {
                                let v = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                                updates.push((fa, v));
                            }
                            i += 2;
                        }
                    }
                    let (target_mod, target_name) = match id_term {
                        Term::Atom(na) => (self.modules[mod_id].name, na),
                        Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                            (Term::Atom(ma), Term::Atom(na)) => (*ma, *na),
                            _ => raise_now!(self.make_error("badrecord")),
                        },
                        _ => raise_now!(self.make_error("badrecord")),
                    };
                    let res = match src {
                        Term::Nil => {
                            // Create new native record from definition
                            if let Some(tmid) = self.ensure_module(target_mod) {
                                if let Some(def) = self.modules[tmid].native_records.get(&target_name).cloned() {
                                    let mut fields = BTreeMap::new();
                                    let upd_map: HashMap<AtomId, Term> = updates.into_iter().collect();
                                    let mut missing = None;
                                    for (fname, default_opt) in &def.fields {
                                        if let Some(v) = upd_map.get(fname) {
                                            fields.insert(*fname, v.clone());
                                        } else if let Some(dv) = default_opt {
                                            fields.insert(*fname, dv.clone());
                                        } else {
                                            missing = Some(*fname);
                                            break;
                                        }
                                    }
                                    if let Some(mf) = missing {
                                        Err(self.make_error_tuple("novalue", Term::Atom(mf)))
                                    } else {
                                        Ok(Term::NativeRec(Rc::new(NativeRecVal {
                                            module: target_mod,
                                            name: target_name,
                                            exported: def.exported,
                                            fields,
                                        })))
                                    }
                                } else {
                                    Err(self.make_error_tuple("badrecord", Term::Atom(target_name)))
                                }
                            } else {
                                Err(self.make_error_tuple("badrecord", Term::Atom(target_name)))
                            }
                        }
                        Term::NativeRec(r) => {
                            if r.module == target_mod && r.name == target_name {
                                let mut fields = r.fields.clone();
                                for (fa, v) in updates { fields.insert(fa, v); }
                                Ok(Term::NativeRec(Rc::new(NativeRecVal {
                                    module: r.module,
                                    name: r.name,
                                    exported: r.exported,
                                    fields,
                                })))
                            } else {
                                Err(self.make_error_tuple("badrecord", Term::NativeRec(r)))
                            }
                        }
                        other => Err(self.make_error_tuple("badrecord", other)),
                    };
                    match res {
                        Ok(nr) => self.store_val(proc_idx, &instr.args[3], nr),
                        Err(e) => {
                            if let Arg::F(0) = instr.args[0] { raise_now!(e); }
                            jump_lbl!(instr.args[0]);
                        }
                    }
                }
                // is_record_accessible Fail Rec Scope
                190 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let scope = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let ext_a = self.intern("external");
                    let cur_mod = self.modules[mod_id].name;
                    let ok = match rec {
                        Term::NativeRec(r) => {
                            if matches!(scope, Term::Atom(a) if a == ext_a) {
                                r.exported
                            } else {
                                r.exported || r.module == cur_mod
                            }
                        }
                        _ => false,
                    };
                    if !ok { jump_lbl!(instr.args[0]); }
                }
                // get_record_field Fail Rec Id Field Dst
                191 => {
                    let rec = self.resolve_val(proc_idx, mod_id, &instr.args[1]);
                    let id_t = self.resolve_val(proc_idx, mod_id, &instr.args[2]);
                    let field = self.resolve_val(proc_idx, mod_id, &instr.args[3]);
                    let (tm, tn) = match id_t {
                        Term::Atom(na) => (self.modules[mod_id].name, na),
                        Term::Tuple(v) if v.len() == 2 => match (&v[0], &v[1]) {
                            (Term::Atom(ma), Term::Atom(na)) => (*ma, *na),
                            _ => (0, 0),
                        },
                        _ => (0, 0),
                    };
                    let val_opt = match (&rec, field) {
                        (Term::NativeRec(r), Term::Atom(fa)) if r.module == tm && r.name == tn => {
                            r.fields.get(&fa).cloned()
                        }
                        _ => None,
                    };
                    if let Some(v) = val_opt {
                        self.store_val(proc_idx, &instr.args[4], v);
                    } else {
                        if let Arg::F(0) = instr.args[0] {
                            raise_now!(self.make_error_tuple("badrecord", rec));
                        }
                        jump_lbl!(instr.args[0]);
                    }
                }
                other => {
                    raise_now!(self.make_error(&format!("unimplemented_opcode_{}", other)));
                }
            }
        }
        StepOutcome::Yield
    }

    fn do_deallocate(&mut self, proc_idx: usize, _n: usize) {
        let p = &mut self.procs[proc_idx];
        p.y_stack.truncate(p.cur_base);
        p.pop_frame();
    }

    /// Finish a call whose value is in x0.
    fn end_call(&mut self, proc_idx: usize, tail: Tail) -> Option<StepOutcome> {
        if let Tail::Last(n) = tail { self.do_deallocate(proc_idx, n); }
        if tail == Tail::No { None } else { self.do_return(proc_idx) }
    }

    /// Jump to an address with the arguments of the function there.
    fn enter(&mut self, proc_idx: usize, mod_id: usize, pc: usize, args: Vec<Term>, tail: Tail) {
        if let Tail::Last(n) = tail { self.do_deallocate(proc_idx, n); }
        let p = &mut self.procs[proc_idx];
        if tail == Tail::No { p.cp = Return::to(p.mod_id, p.pc); }
        for (x, a) in p.x.iter_mut().zip(args) { *x = a; }
        (p.mod_id, p.pc) = (mod_id, pc);
    }

    /// Call an exported function: a BIF, erlang:apply/2,3 or BEAM code.
    fn call_export(&mut self, proc_idx: usize, m: AtomId, f: AtomId, args: Vec<Term>, tail: Tail)
        -> Result<Option<StepOutcome>, Exc>
    {
        if self.replaced(m, f, args.len()) {
            if let Some((mod_id, pc)) = self.find_export(m, f, args.len()) {
                self.enter(proc_idx, mod_id, pc, args, tail);
                return Ok(None);
            }
        }
        if m == atom::ERLANG && args.len() == 1 && matches!(f, atom::ERROR | atom::EXIT | atom::THROW) {
            return Err(Exc::new(f, args[0].clone()));
        }
        if m == atom::ERLANG {
            match (self.atoms.get(f), &args[..]) {
                ("apply", [Term::Atom(m), Term::Atom(f), list]) => {
                    if let Some(list) = list.to_vec() { return self.call_export(proc_idx, *m, *f, list, tail); }
                }
                ("apply", [fun, list]) => {
                    if let Some(list) = list.to_vec() { return self.call_fun(proc_idx, fun, list, tail); }
                }
                ("call_on_load_function", [Term::Atom(m)]) => {
                    if let Some(&mod_id) = self.mod_by_name.get(m) {
                        // The function that holds the on_load instruction.
                        let module = self.module(mod_id);
                        let (mut functions, mut found) = (0, None);
                        decode_code(&module.packed[0], None, |_, op, _| match op { 2 => functions += 1, 149 => found = Some(functions - 1), _ => {} }).unwrap();
                        if let Some(f) = found {
                            let f = &self.modules[mod_id].functions[f];
                            let label = f.entry as usize;
                            let pc = self.entry(mod_id, label);
                            self.enter(proc_idx, mod_id, pc, vec![], tail);
                            return Ok(None);
                        }
                    }
                }
                ("hibernate", [Term::Atom(m), Term::Atom(f), list]) => {
                    if let Some(list) = list.to_vec() {
                        // The stack is dropped: M:F runs when a message arrives.
                        let p = &mut self.procs[proc_idx];
                        p.frames.clear();
                        p.y_stack.clear();
                        (p.cp, p.cur_base, p.cur_size, p.recv_pos) = (None, 0, 0, 0);
                        if let Some(out) = self.call_export(proc_idx, *m, *f, list, Tail::Only)? { return Ok(Some(out)); }
                        if !self.procs[proc_idx].mailbox.is_empty() { return Ok(None); }
                        self.procs[proc_idx].state = ProcState::Waiting(None);
                        return Ok(Some(StepOutcome::Waiting));
                    }
                }
                _ => {}
            }
        }
        if args.len() == 3 && self.atoms.get(f) == "run" && self.atoms.get(m) == "re" {
            if let Some(args) = kylix_bif::re_global(self, &args) {
                let grun = self.intern("grun");
                return self.call_export(proc_idx, m, grun, args, tail);
            }
        }
        // As in ERTS, the encodings that are not the common ones are read in Erlang.
        if args.len() == 2 && self.atoms.get(m) == "unicode" && !matches!(args[1], Term::Atom(e) if matches!(self.atoms.get(e), "latin1" | "utf8" | "unicode")) {
            let slow = match self.atoms.get(f) { "characters_to_list" => "characters_to_list_int", "characters_to_binary" => "characters_to_binary_int", _ => "" };
            if !slow.is_empty() { let slow = self.intern(slow); return self.call_export(proc_idx, m, slow, args, tail); }
        }
        self.may_stop = true;
        let result = kylix_bif::try_bif(self, proc_idx, m, f, &args);
        self.may_stop = false;
        if self.began { return self.began(proc_idx, (m, f), args, tail); }
        if let Some(result) = result {
            match self.procs[proc_idx].state {
                // The BIF runs again when the process wakes up.
                ProcState::Waiting(_) => { self.procs[proc_idx].pc -= 1; return Ok(Some(StepOutcome::Waiting)); }
                ProcState::Exited(_) => return Ok(Some(StepOutcome::Waiting)),
                ProcState::Runnable => {}
            }
            self.procs[proc_idx].x[0] = result.map_err(|e| self.bif_error(m, f, &args, e))?;
            return Ok(self.end_call(proc_idx, tail));
        }
        if let Some((mod_id, pc)) = self.find_export(m, f, args.len()) {
            self.enter(proc_idx, mod_id, pc, args, tail);
            return Ok(None);
        }
        // As in ERTS, error_handler loads the module or raises undef, or the module of the process flag.
        let (mut handler, undefined) = (self.intern("error_handler"), self.intern("undefined_function"));
        if let Some(Term::Atom(own)) = self.procs[proc_idx].rare.flags.get(&handler) { handler = *own; }
        if m == handler || !self.mod_by_name.contains_key(&handler) { return Err(self.make_undef(m, f, &args)); }
        self.last_undef = Some(format!("{}:{}/{}", self.atoms.get(m), self.atoms.get(f), args.len()));
        let call = vec![Term::Atom(m), Term::Atom(f), Term::list(args)];
        self.call_export(proc_idx, handler, undefined, call, tail)
    }

    fn call_fun(&mut self, proc_idx: usize, fun: &Term, mut args: Vec<Term>, tail: Tail)
        -> Result<Option<StepOutcome>, Exc>
    {
        let Term::Fun(value) = fun else { return Err(self.make_error_tuple("badfun", fun.clone())) };
        if args.len() != value.arity() {
            return Err(self.make_error_tuple("badarity", Term::tuple(vec![fun.clone(), Term::list(args)])));
        }
        // The code of a fun, which may have come from another node before the module was here.
        let found = match &**value {
            FunVal::Local { code, entry_label, .. } => (!self.modules[*code].gone()).then_some((*code, *entry_label)),
            FunVal::Unknown { module, index, md5, .. } => self.modules.iter().position(|m| m.name == *module && !m.gone() && m.md5 == *md5)
                .and_then(|code| Some((code, self.modules[code].lambdas.iter().find(|l| l.index == *index)?.label))),
            FunVal::Export { .. } => None,
        };
        match &**value {
            FunVal::Local { env, .. } | FunVal::Unknown { env, .. } if found.is_some() => {
                let (code, entry_label) = found.as_ref().unwrap();
                args.extend(env.iter().cloned());
                let pc = self.entry(*code, *entry_label);
                self.enter(proc_idx, *code, pc, args, tail);
                Ok(None)
            }
            FunVal::Export { module, func, .. } => self.call_export(proc_idx, *module, *func, args, tail),
            // As in ERTS, error_handler loads the module and calls it again.
            FunVal::Local { module, .. } | FunVal::Unknown { module, .. } if !self.mod_by_name.contains_key(module) => {
                let (handler, undefined) = (self.intern("error_handler"), self.intern("undefined_lambda"));
                self.call_export(proc_idx, handler, undefined, vec![Term::Atom(*module), fun.clone(), Term::list(args)], tail)
            }
            _ => Err(self.make_error_tuple("badfun", fun.clone())),
        }
    }


    fn do_return(&mut self, proc_idx: usize) -> Option<StepOutcome> {
        let p = &mut self.procs[proc_idx];
        if let Some((rmod, rpc)) = p.cp.take().map(Return::at) {
            p.mod_id = rmod;
            p.pc = rpc;
            None
        } else {
            Some(StepOutcome::Done(p.x[0].clone()))
        }
    }

    fn exec_bs_create_bin(&mut self, proc_idx: usize, mod_id: usize, segments: &[Segment]) -> Result<BinVal, Exc> {
        if let Some(b) = self.short_bin(proc_idx, mod_id, segments) { return Ok(b); }
        let mut out = std::mem::take(&mut self.building);
        out.clear();
        let made = self.build_bin(proc_idx, mod_id, segments, &mut out);
        // The memory of a long one goes with it, unless it is much more than it needs.
        let result = match made {
            Some((None, bits)) if out.len() > 4096 => Ok(BinVal::new(std::mem::take(&mut out), bits)),
            Some((None, bits)) if out.len() > SHORT => Ok(BinVal::new(out.to_vec(), bits)),
            Some((None, bits)) => Ok(BinVal::short(&out, bits)),
            Some((Some(whole), _)) => Ok(whole),
            None => Err(self.make_error("badarg")),
        };
        if out.capacity() <= 65536 { self.building = out; }
        result
    }

    /// A new binary of up to `SHORT` bytes, of integers of up to 64 bits, strings and whole binaries. None if there is
    /// something else, or what is wrong: `build_bin` does it, from the start.
    #[inline]
    fn short_bin(&self, proc_idx: usize, mod_id: usize, segments: &[Segment]) -> Option<BinVal> {
        // `at` counts the bits. The last ones, after a multiple of 64, are in `word`, from the highest on.
        let (mut out, mut at, mut word) = ([std::mem::MaybeUninit::<u64>::uninit(); SHORT / 8 + 1], 0, 0u64);
        let p = &self.procs[proc_idx];
        let number = |a: &Arg| match a {
            Arg::X(i) => if let Term::Int(v) = p.x[*i] { Some(v) } else { None },
            Arg::Y(i) => if let Term::Int(v) = p.y_stack[p.cur_base + i] { Some(v) } else { None },
            Arg::I(v) => Some(*v),
            _ => None,
        };
        for seg in segments {
            let bytes = match seg.kind {
                atom::INTEGER => {
                    let n = match seg.bits { Some(n) => n, None => usize::try_from(number(&seg.size)?).ok()?.checked_mul(seg.unit)? };
                    let v = number(&seg.value)? as u64;
                    if n > 64 || at + n > SHORT * 8 { return None; }
                    if n == 0 { continue; }
                    let high = if !seg.little { v << (64 - n) } else if n % 8 == 0 { v.swap_bytes() & u64::MAX << (64 - n) } else { return None };
                    let used = at % 64;
                    word |= high >> used;
                    if used + n >= 64 {
                        out[at / 64].write(word.to_be());
                        word = if used == 0 { 0 } else { high << (64 - used) };
                    }
                    at += n;
                    continue;
                }
                atom::STRING => {
                    let (Arg::U(from), Some(n)) = (&seg.value, match seg.size { Arg::U(n) => Some(n), Arg::I(n) => Some(n as usize), _ => None }) else { return None };
                    &self.modules[mod_id].strings[*from..from + n]
                }
                atom::BINARY | atom::APPEND | atom::PRIVATE_APPEND if seg.whole => {
                    let b = match seg.value { Arg::X(i) => &p.x[i], Arg::Y(i) => &p.y_stack[p.cur_base + i], _ => return None };
                    let Term::Bin(b) = b else { return None };
                    if seg.unit != 8 || b.slice().is_some() || b.bit_len() % 8 != 0 { return None; }
                    b.bytes()
                }
                _ => return None,
            };
            if at % 8 != 0 || at / 8 + bytes.len() > SHORT { return None; }
            out[at / 64].write(word.to_be());
            // SAFETY: there is room for them, as was just seen.
            unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), (out.as_mut_ptr() as *mut u8).add(at / 8), bytes.len()); }
            at += bytes.len() * 8;
            word = if at % 64 == 0 { 0 } else { unsafe { u64::from_be(out[at / 64].assume_init()) & !(u64::MAX >> (at % 64)) } };
        }
        out[at / 64].write(word.to_be());
        // SAFETY: the words before `at` were all written.
        Some(unsafe { BinVal::words(out.as_ptr() as *const u64, at) })
    }

    /// The segments go to `out`; or, after a binary that can grow, right after it, and then the
    /// result comes ready.
    fn build_bin(&mut self, proc_idx: usize, mod_id: usize, segments: &[Segment], out: &mut Vec<u8>) -> Option<(Option<BinVal>, usize)> {
        let mut bw = BitWriter { bytes: std::mem::take(out), bit_len: 0 };
        let mut grows = false;
        // Integers of a known size go together, up to 64 bits at a time.
        let (mut some, mut held) = (0u64, 0usize);
        for (i, seg) in segments.iter().enumerate() {
            if let Some(n) = seg.small() {
                let p = &self.procs[proc_idx];
                let v = match seg.value { Arg::X(i) => &p.x[i], Arg::Y(i) => &p.y_stack[p.cur_base + i], Arg::I(v) => &Term::Int(v), _ => &Term::Nil };
                if let Term::Int(v) = v {
                    if held + n > 64 { bw.push_bits(some, held); held = 0; }
                    some = some << n | *v as u64 & u64::MAX >> (64 - n);
                    held += n;
                    continue;
                }
            }
            bw.push_bits(some, held);
            held = 0;
            let Segment { kind, unit, little, .. } = *seg;
            if kind == atom::STRING {
                let off = match seg.value { Arg::U(o) => o, _ => 0 };
                let len = match seg.size { Arg::U(n) => n, Arg::I(n) => n as usize, _ => 0 };
                bw.push_bytes(&self.modules[mod_id].strings[off..off + len]);
                continue;
            }
            let mut tmp = Term::Nil;
            let val = self.peek(proc_idx, mod_id, &seg.value, &mut tmp);
            let sz = if seg.bits.is_some() { Term::Nil } else { self.resolve_val(proc_idx, mod_id, &seg.size) };
            let bits = || seg.bits.or_else(|| match sz { Term::Int(n) if n >= 0 => (n as usize).checked_mul(unit), _ => None });
            match kind {
                atom::INTEGER => {
                    let nbits = bits()?;
                    match val {
                        Term::Int(n) if nbits <= 64 && !little => bw.push_bits(*n as u64, nbits),
                        Term::Int(n) if nbits <= 64 && nbits % 8 == 0 => bw.push_bytes(&n.to_le_bytes()[..nbits / 8]),
                        _ => bw.push_int(&val.as_bigint()?, nbits, little),
                    }
                }
                atom::FLOAT => {
                    let f = val.as_f64().filter(|f| f.is_finite())?;
                    match (bits()?, little) {
                        (16, false) => bw.push_bytes(&f16_bits(f).to_be_bytes()),
                        (16, true) => bw.push_bytes(&f16_bits(f).to_le_bytes()),
                        (64, false) => bw.push_bytes(&f.to_be_bytes()),
                        (64, true) => bw.push_bytes(&f.to_le_bytes()),
                        (32, false) => bw.push_bytes(&(f as f32).to_be_bytes()),
                        (32, true) => bw.push_bytes(&(f as f32).to_le_bytes()),
                        _ => return None,
                    }
                }
                atom::BINARY | atom::APPEND | atom::PRIVATE_APPEND => {
                    let Term::Bin(b) = val else { return None };
                    let nbits = match sz {
                        Term::Atom(atom::ALL) if unit == 0 || b.bit_len() % unit == 0 => b.bit_len(),
                        _ => bits().filter(|n| *n <= b.bit_len())?,
                    };
                    if i == 0 && segments.len() > 1 && nbits == b.bit_len() && b.can_grow(seg.last && matches!(seg.value, Arg::X(_))) {
                        // The bits of a last byte with room go with the new ones.
                        grows = true;
                        let used = nbits % 8;
                        if used > 0 { bw = BitWriter { bytes: { let mut v = bw.bytes; v.push(b.bytes()[nbits / 8]); v }, bit_len: used }; }
                    } else { bw.push_bin(b, nbits); }
                }
                atom::UTF8 | atom::UTF16 | atom::UTF32 => {
                    let Term::Int(n) = val else { return None };
                    let c = u32::try_from(*n).ok().and_then(char::from_u32)?;
                    match kind {
                        atom::UTF8 => bw.push_bytes(c.encode_utf8(&mut [0; 4]).as_bytes()),
                        atom::UTF16 => for u in c.encode_utf16(&mut [0; 2]) { bw.push_bytes(&if little { u.to_le_bytes() } else { u.to_be_bytes() }) },
                        _ => bw.push_bytes(&if little { (c as u32).to_le_bytes() } else { (c as u32).to_be_bytes() }),
                    }
                }
                _ => return None,
            }
        }
        bw.push_bits(some, held);
        *out = bw.bytes;
        let whole = grows.then(|| {
            // Nothing can fail from here: who does not need the first one any more gives it.
            let first = match segments[0].value {
                Arg::X(i) if segments[0].last => std::mem::replace(&mut self.procs[proc_idx].x[i], Term::Nil),
                ref v => self.resolve_val(proc_idx, mod_id, v),
            };
            let Term::Bin(b) = first else { unreachable!() };
            // SAFETY: `can_grow`, and only this thread has it.
            unsafe { let len = b.bit_len() / 8 * 8 + bw.bit_len; b.grow(out, len) }
        });
        Some((whole, bw.bit_len))
    }

    fn exec_bs_match(&mut self, proc_idx: usize, mod_id: usize, ctx_arg: &Arg, cmds_arg: &Arg) -> bool {
        let items = match cmds_arg { Arg::List(v) => v, _ => return false };
        let ctx_t = self.resolve_val(proc_idx, mod_id, ctx_arg);
        let c = match ctx_t { Term::MatchCtx(c) => c, _ => return false };
        let mut i = 0;
        let lit_a = self.intern("little");
        let nat_a = self.intern("native");
        let sig_a = self.intern("signed");
        while i < items.len() {
            let cmd = match self.resolve_val(proc_idx, mod_id, &items[i]) {
                Term::Atom(a) => self.atoms.get(a).to_string(),
                _ => return false,
            };
            i += 1;
            match cmd.as_str() {
                "ensure_at_least" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    let unit = match items[i + 1] { Arg::U(n) => n, _ => 1 };
                    i += 2;
                    let b = c.borrow();
                    let rem = b.bin.bit_len().saturating_sub(b.bit_pos);
                    if rem < stride || (unit > 0 && (rem - stride) % unit != 0) { return false; }
                }
                "ensure_exactly" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    i += 1;
                    let b = c.borrow();
                    if b.bin.bit_len().saturating_sub(b.bit_pos) != stride { return false; }
                }
                "skip" => {
                    let stride = match items[i] { Arg::U(n) => n, _ => 0 };
                    i += 1;
                    let mut b = c.borrow_mut();
                    if b.bit_pos + stride > b.bin.bit_len() { return false; }
                    b.bit_pos += stride;
                }
                "integer" | "binary" => {
                    let _live = &items[i];
                    let flags_t = self.resolve_val(proc_idx, mod_id, &items[i + 1]);
                    let sz = match items[i + 2] { Arg::U(n) => n, _ => 0 };
                    let unit = match items[i + 3] { Arg::U(n) => n, _ => 1 };
                    let dst = items[i + 4].clone();
                    i += 5;
                    let mut little = false;
                    let mut signed = false;
                    if let Some(fl) = flags_t.to_vec() {
                        for f in fl {
                            if let Term::Atom(a) = f {
                                if a == lit_a || a == nat_a { little = true; }
                                if a == sig_a { signed = true; }
                            }
                        }
                    }
                    let nbits = sz * unit;
                    let val = {
                        let mut b = c.borrow_mut();
                        if b.bit_pos + nbits > b.bin.bit_len() { return false; }
                        let v = if cmd == "integer" {
                            bs_read_int(&b.bin, b.bit_pos, nbits, little, signed)
                        } else {
                            Some(Term::Bin(b.bin.part(b.bit_pos, nbits)))
                        };
                        if v.is_some() { b.bit_pos += nbits; }
                        v
                    };
                    if let Some(v) = val { self.store_val(proc_idx, &dst, v); } else { return false; }
                }
                "get_tail" => {
                    let _live = &items[i];
                    let _unit = &items[i + 1];
                    let dst = items[i + 2].clone();
                    i += 3;
                    let sub = {
                        let b = c.borrow();
                        let rem = b.bin.bit_len().saturating_sub(b.bit_pos);
                        b.bin.part(b.bit_pos, rem)
                    };
                    self.store_val(proc_idx, &dst, Term::Bin(sub));
                }
                "=:=" => {
                    let _live = &items[i];
                    let nbits = match items[i + 1] { Arg::U(n) => n, _ => 0 };
                    let want = self.resolve_val(proc_idx, mod_id, &items[i + 2]);
                    i += 3;
                    let mut b = c.borrow_mut();
                    if b.bit_pos + nbits > b.bin.bit_len() { return false; }
                    let got = bs_read_int(&b.bin, b.bit_pos, nbits, false, false);
                    if let Some(g) = got {
                        if term_eq_exact(&g, &want) { b.bit_pos += nbits; } else { return false; }
                    } else { return false; }
                }
                _ => return false,
            }
        }
        true
    }
}

// ============================================================================
// 6. Compact Code: what the interpreter runs most of the time
// ============================================================================
//
// When a module first runs, its instructions become fixed-size operations.
// - An operand is a number whose low bits choose a base address (X registers,
//   Y registers or the module's constants), so reading one needs no branches.
// - An analysis of the last use of each register lets a value be moved instead
//   of copied. A tuple or map without other owners is then changed in place.
// - A call to another module remembers its destination.
// Anything else, and every error, is left to step_proc at the same instruction.

/// Bits 0-1: base. Bit 2: this is the last use of the register. The rest: index.
type Operand = u32;
const IN_X: Operand = 0;
const IN_Y: Operand = 1;
const IN_K: Operand = 2;
const LAST: Operand = 4;
/// Jump target of operations that raise instead of jumping: leave it to step_proc.
const RAISES: u32 = 0;

#[derive(Clone, Copy, PartialEq, Debug)]
#[repr(u8)]
enum Do {
    Slow, Move, Swap, IsType, IsBool, IsBinary, IsFun, Arity, Tagged, EqAtom, NeAtom, EqInt, NeInt, Eq, Ne, Lt, Ge, Gt, Le, EqNum, NeNum,
    Jump, Select, SelectArity, Call, CallOnly, CallLast, CallExt, CallFun, Send, Return, Allocate, Deallocate, Trim,
    GetList, GetHead, GetTail, Element, PutList, PutLists, PutTuple, SetElements, MakeFun, PutMap, GetMap, GetMaps,
    Add, Sub, AddInt, Mul, And, Or, Xor, Bif1, Bif2, This, Seek, Peek, PeekNext, Accept,
    MakeBin, BinStart, BinInt, BinPart, BinSkip, BinString, BinEnd, BinRest, BinUtf8, BinPosition, BinSeek, BinNeed, BinIs,
    // Two or more of those above, one after the other: see `join`.
    Moves, MovesCall, MovesCallOnly, MovesCallLast, MovesReturn, MovesLeave, IsList, Elements, Leave,
    // The machine code of the function goes on from here: see `jit`.
    Native,
}

/// An operation as it is made. `pack` gives the one that runs.
#[derive(Clone, Copy)]
struct Draft {
    code: Do,
    flag: u8,
    n: u16,
    a: u32,
    b: u32,
    c: u32,
    /// Operation to jump to, counted from this one.
    to: u32,
    /// The instruction it comes from.
    pc: u32,
}

/// All of them take 16 bytes: the code of a program is much of its memory. What is nearly always small has 16 bits, and
/// an instruction with something that does not fit is left to step_proc.
#[derive(Clone, Copy)]
#[repr(C, align(8))]
pub struct Op { code: Do, flag: u8, n: u16, a: u16, to: i16, b: u32, c: u32 }

impl Draft {
    /// The distance of a jump is still a label: a function that is too long for them is another matter (`FAR`).
    fn fits(&self) -> bool { self.a <= u16::MAX as u32 }

    fn pack(self) -> Op {
        let Draft { code, flag, n, a, b, c, to, pc } = self;
        let o = Op { code, flag, n, a: a as u16, to: to as i32 as i16, b, c };
        match code {
            // The label in `a` and `n`, the address of the operation in 48 bits, and `pc` in the others.
            Do::Call | Do::CallOnly | Do::CallLast => Op { n: (a >> 16) as u16, to: pc as i16, b: 0, c: pc & 0xffff0000, ..o },
            Do::Slow | Do::CallExt | Do::CallFun => Op { b: pc, ..o },
            _ => o,
        }
    }
}

impl Op {
    #[inline(always)]
    fn a(&self) -> Operand { self.a as Operand }
    #[inline(always)]
    fn to(&self) -> u32 { self.to as i32 as u32 }
    /// The same of any operation: a call has something else there.
    fn jump(&self) -> u32 { if matches!(self.code, Do::Call | Do::CallOnly | Do::CallLast) { RAISES } else { self.to() } }
    /// Of a call in the module: the operation where it goes, or null while it is not known.
    #[inline(always)]
    fn known(&self) -> *const Op { (self.b as u64 | (self.c as u64 & 0xffff) << 32) as *const Op }
    #[inline(always)]
    fn with(self, to: u64) -> Op { Op { b: to as u32, c: self.c & 0xffff0000 | (to >> 32) as u32, ..self } }
    fn label(&self) -> usize { self.a as usize | (self.n as usize) << 16 }
    /// The instruction of a call in the module.
    #[inline(always)]
    fn pc(&self) -> usize { (self.to as u16 as u32 | self.c & 0xffff0000) as usize }
}

/// select_val with integers or atoms only: sorted keys and where they lead.
struct Select { atoms: bool, keys: Vec<i64>, to: Vec<u32> }

/// A part of a binary to build.
struct Segment { kind: AtomId, unit: usize, little: bool, last: bool, size: Arg, value: Arg,
    /// The bits, if they are known.
    bits: Option<usize>,
    /// All of a binary.
    whole: bool }

impl Segment {
    /// The bits of an integer that has few of them.
    #[inline(always)]
    fn small(&self) -> Option<usize> { if self.kind == atom::INTEGER && !self.little { self.bits.filter(|n| (1..64).contains(n)) } else { None } }
    /// What the instruction says, or None if there is something else in it.
    fn all(m: &BeamModule, list: &Arg) -> Option<Vec<Segment>> {
        let Arg::List(items) = list else { return None };
        items.chunks_exact(6).map(|s| {
            let Arg::A(kind) = s[0] else { return None };
            let little = matches!(&s[3], Arg::Lit(i) if m.literals[*i].cells().any(|f| matches!(*f, Term::Atom(atom::LITTLE | atom::NATIVE))));
            let unit = match s[2] { Arg::U(u) => u, _ => 1 };
            let bits = match s[5] { Arg::U(n) => n.checked_mul(unit), Arg::I(n) => usize::try_from(n).ok().and_then(|n| n.checked_mul(unit)), _ => None };
            Some(Segment { kind: m.atoms[kind as usize], unit, little, last: false, size: s[5].clone(), value: s[4].clone(), bits, whole: matches!(s[5], Arg::A(a) if m.atoms[a as usize] == atom::ALL) })
        }).collect()
    }
}

/// Where a call to another module leads, while `Vm::code_version` does not change. In a call to a fun it is the last
/// one called there: of a function of a module, `label` is its place. Of an exported one, `op` is the name,
/// `module` tells whether it is native and `label` is 0.
#[derive(Clone, Copy)]
struct Link { version: u32, module: u32, label: u32, op: *const Op, bif: Option<kylix_bif::Direct> }

pub struct Compact {
    /// One for each `Piece` of the module. They never move.
    pieces: Vec<Box<[Op]>>,
    /// Instruction -> operation: its piece and, in the low bits (`INDEX`), its place there.
    at: Vec<u32>,
    /// Where each piece is in memory, in order, and the copy that its machine code has.
    places: Vec<(*const Op, u32)>,
    constants: Vec<Term>,
    /// The simple ones, to use them again.
    known: HashMap<Constant, Operand>,
    lists: Vec<Operand>,
    selects: Vec<Select>,
    /// Of the binaries to build.
    segments: Vec<Vec<Segment>>,
    links: Vec<std::cell::Cell<Link>>,
}

/// Functions of a module, and operations of a function, that `Compact::at` can tell.
const INDEX: u32 = 18;

impl Compact {
    #[inline(always)]
    fn op(&self, pc: usize) -> *const Op {
        // SAFETY: an instruction of the module, whose piece is here.
        unsafe { let at = *self.at.get_unchecked(pc); (*self.pieces.as_ptr().add((at >> INDEX) as usize)).as_ptr().add((at & ((1 << INDEX) - 1)) as usize) }
    }

    fn place(&mut self, ops: &[Op], piece: u32) {
        let place = (ops.as_ptr(), piece);
        self.places.insert(self.places.partition_point(|p| *p < place), place);
    }

    /// The instruction that an operation comes from. Those that are often left to step_proc know it.
    fn pc(&self, op: *const Op, m: &BeamModule) -> usize {
        // SAFETY: an operation of this module.
        let o = unsafe { &*op };
        match o.code {
            Do::Slow | Do::CallExt | Do::CallFun => return o.b as usize,
            Do::Call | Do::CallOnly | Do::CallLast => return o.pc(),
            _ => {}
        }
        let (start, piece) = self.places[self.places.partition_point(|p| p.0 <= op) - 1];
        let (place, piece) = (piece << INDEX | (op as usize - start as usize) as u32 / std::mem::size_of::<Op>() as u32, &m.code[piece as usize]);
        let from = piece.start as usize;
        from + self.at[from..from + piece.len as usize].partition_point(|at| *at <= place) - 1
    }

    fn memory(&self) -> usize {
        use std::mem::{size_of, size_of_val};
        self.pieces.iter().map(|p| size_of_val(&**p)).sum::<usize>() + size_of_val(&self.at[..]) + size_of_val(&self.places[..]) + size_of_val(&self.constants[..]) + size_of_val(&self.lists[..])
            + size_of_val(&self.selects[..]) + self.segments.iter().map(|s| size_of_val(s) + size_of_val(&s[..])).sum::<usize>() + size_of_val(&self.links[..]) + self.known.capacity() * size_of::<(Constant, Operand)>()
    }
}

const fn kinds(list: &[u8]) -> u32 {
    let (mut mask, mut i) = (0, 0);
    while i < list.len() { mask |= 1 << list[i]; i += 1; }
    mask
}

/// A term as two numbers: its kind, and what it holds (an atom is above its kind). The interpreter
/// moves terms like this. In pieces, the processor would wait at each move: it can not read at once
/// what was written in parts a moment before.
type Raw = [u64; 2];

impl Term {
    #[inline(always)]
    fn kind(&self) -> u8 {
        // SAFETY: a repr(u8) enum starts with its discriminant.
        unsafe { *(self as *const Term as *const u8) }
    }
    /// The halves of the term that a function has just given. It wrote the kind, which is a byte, and the compiler copies
    /// an Option as 8 bytes and 8 bytes: the processor would wait some 45 cycles for the write to end. So it is read as
    /// it was written.
    #[inline(always)]
    fn made(v: &std::mem::ManuallyDrop<Option<Term>>) -> Option<Raw> {
        let Some(t) = &**v else { return None };
        // SAFETY: a term is these 16 bytes, and whoever made it forgets it.
        unsafe {
            let p = t as *const Term;
            Some([(p as *const u8).read_volatile() as u64 | ((p as *const u32).add(1).read_volatile() as u64) << 32, (p as *const u64).add(1).read_volatile()])
        }
    }
    /// The halves of a term, that go to whoever calls.
    #[inline(always)]
    fn into_raw(self) -> Raw {
        let t = std::mem::ManuallyDrop::new(self);
        // Not as `load`: the compiler has just written the kind, which is a byte, and the processor would wait for that
        // write to end before a read of the 8 bytes where it is. This one may not even need the memory.
        match &*t {
            Term::Atom(a) => [kind::ATOM as u64 | (*a as u64) << 32, 0],
            Term::Nil => [kind::NIL as u64, 0],
            Term::CatchTag { .. } => unsafe { Term::load(&*t) },
            // SAFETY: all the others have a number of 8 bytes or a pointer in the second half.
            _ => [t.kind() as u64, unsafe { *(&*t as *const Term as *const u64).add(1) }],
        }
    }
    #[inline(always)]
    unsafe fn from_raw(raw: Raw) -> Term { std::mem::transmute(raw) }
    /// Volatile keeps the compiler from joining the halves.
    #[inline(always)]
    unsafe fn load(from: *const Term) -> Raw { let p = from as *const u64; [p.read_volatile(), p.add(1).read_volatile()] }
    #[inline(always)]
    unsafe fn store(to: *mut Term, raw: Raw) { let p = to as *mut u64; p.write_volatile(raw[0]); p.add(1).write_volatile(raw[1]); }
    /// The same in one write, for who reads the 16 bytes at once.
    #[inline(always)]
    unsafe fn store_whole(to: *mut Term, raw: Raw) {
        #[cfg(target_arch = "x86_64")]
        { use std::arch::x86_64::*; _mm_storeu_si128(to as *mut __m128i, _mm_set_epi64x(raw[1] as i64, raw[0] as i64)); }
        #[cfg(not(target_arch = "x86_64"))]
        Term::store(to, raw);
    }
    /// Count one more reference to what a term refers to. All its copies have the same halves, but
    /// for the padding.
    #[inline(always)]
    unsafe fn retain(raw: &Raw) { std::mem::forget((*(raw as *const Raw as *const Term)).clone()); }

    /// The same as to drop it, with no call for the most common: a tuple or a list that others have.
    #[inline(always)]
    fn end(self) { match self { Term::Tuple(t) => drop(t), Term::Cons(l) => drop(l), t => drop(t) } }

    /// A copy, with no call for what needs no counting
    #[inline(always)]
    fn copy(&self) -> Term { unsafe { Term::from_raw(self.copy_raw()) } }
    #[inline(always)]
    fn copy_raw(&self) -> Raw {
        // SAFETY: what is not plain is counted.
        unsafe { let v = Term::load(self); if !self.is_plain() { Term::retain(&v); } v }
    }
    /// Take what is in a place that someone else will write or forget.
    #[inline(always)]
    fn take_raw(&mut self) -> Raw {
        // SAFETY: only one of both keeps the reference.
        unsafe { let v = Term::load(self); if !self.is_plain() { Term::store(self, [kind::NIL as u64, 0]); } v }
    }

    /// `=:=`, with no call where the kinds are enough to know
    #[inline(always)]
    fn equals(&self, other: &Term) -> bool {
        const SEVERAL_KINDS: u32 = kinds(&[kind::INT, kind::BIGINT, kind::REF, kind::HANDLE]);
        match (self, other) {
            (Term::Int(a), Term::Int(b)) => a == b,
            (Term::Atom(a), Term::Atom(b)) => a == b,
            _ if self.kind() != other.kind() && SEVERAL_KINDS >> self.kind() & 1 == 0 => false,
            _ => term_eq_exact(self, other),
        }
    }

    /// Whether both are the same tuple, map or function in memory, and so equal without a look inside.
    #[inline(always)]
    fn is(&self, other: &Term) -> bool {
        // SAFETY: only copies of the halves, to compare them.
        let ([a, x], [b, y]) = unsafe { (Term::load(self), Term::load(other)) };
        x == y && a as u8 == b as u8 && matches!(a as u8, kind::TUPLE | kind::MAP | kind::FUN)
    }

    /// Whether copying it needs no reference counting.
    #[inline(always)]
    fn is_plain(&self) -> bool { self.kind() < kind::CONS }
}

/// Discriminants of `Term`; from CONS on, they are references to shared data.
mod kind {
    pub const INT: u8 = 0; pub const FLOAT: u8 = 1; pub const ATOM: u8 = 2; pub const NIL: u8 = 3; pub const PID: u8 = 4;
    pub const PORT: u8 = 5; pub const REF: u8 = 6; pub const CONS: u8 = 8; pub const TUPLE: u8 = 9; pub const BIGINT: u8 = 10;
    pub const BIN: u8 = 11; pub const MAP: u8 = 12; pub const FUN: u8 = 13; pub const HANDLE: u8 = 15;
    #[cfg(stencils)]
    pub const MATCH: u8 = 16;
}

/// Sets of X and Y registers.
#[derive(Clone, Copy, PartialEq, Default)]
struct Live { x: u128, y: u128 }

impl Live {
    fn add(&mut self, o: Live) { self.x |= o.x; self.y |= o.y; }
    fn common(self, o: Live) -> Live { Live { x: self.x & o.x, y: self.y & o.y } }
    fn meets(self, o: Live) -> bool { self.common(o) != Live::default() }
    fn without(self, o: Live) -> Live { Live { x: self.x & !o.x, y: self.y & !o.y } }
    /// The bit of an X register: the last ones are for the first floats.
    fn bit(x: usize) -> Option<usize> { if x < 112 { Some(x) } else { x.checked_sub(REGISTERS - 16).map(|n| n + 112) } }
    fn first_x(n: usize) -> Live { Live { x: if n >= 128 { u128::MAX } else { (1 << n) - 1 }, y: 0 } }
    /// Add the registers of an operand. False if one is out of range.
    fn mark(&mut self, a: &Arg) -> bool {
        match a {
            Arg::X(i) if Live::bit(*i).is_some() => self.x |= 1 << Live::bit(*i).unwrap(),
            Arg::Y(i) if *i < 128 => self.y |= 1 << i,
            Arg::X(_) | Arg::Y(_) => return false,
            Arg::List(l) => return l.iter().all(|a| self.mark(a)),
            _ => {}
        }
        true
    }
}

/// Which operands an instruction writes.
fn written(op: u8) -> &'static [usize] {
    match op {
        164 | 172 => &[0],
        9 | 23 | 64 | 96 | 97 | 162 | 163 | 165 | 167 | 171 => &[1],
        65 => &[1, 2],
        66 | 69 | 102 | 154 | 155 => &[2],
        10 | 98..=101 | 166 | 170 | 181 => &[3],
        11 | 124 | 138 | 140 | 142 | 177 => &[4],
        125 | 185 => &[5],
        117..=119 | 152 => &[6],
        _ => &[],
    }
}

const ALL_X: Live = Live { x: u128::MAX, y: 0 };

/// What an instruction reads and writes, or None if it has registers out of range.
fn effects(instr: &Instr) -> Option<(Live, Live)> {
    let arity = |n: usize| match instr.args.get(n) { Some(Arg::U(n)) => *n, _ => 0 };
    let (mut uses, mut defs) = (Live::default(), Live::default());
    for (n, a) in instr.args.iter().enumerate() {
        if !(if written(instr.op).contains(&n) { defs.mark(a) } else { uses.mark(a) }) { return None; }
    }
    match instr.op {
        4..=8 | 78 => { uses.add(Live::first_x(arity(0))); defs = ALL_X; }
        75 => { uses.add(Live::first_x(arity(0) + 1)); defs = ALL_X; }
        178 => { uses.add(Live::first_x(arity(1))); defs = ALL_X; }
        112 | 113 => { uses.add(Live::first_x(arity(0) + 2)); defs = ALL_X; }
        2 => uses.add(Live::first_x(arity(2))),
        3 | 19 | 133 | 160 => uses.add(Live::first_x(1)),
        20 => uses.add(Live::first_x(2)),
        161 => uses.add(Live::first_x(3)),
        OP_NIF | OP_BIF => uses.add(ALL_X),
        _ => {}
    }
    Some((uses, defs))
}

/// Whether the next instruction may come after this one.
fn falls(op: u8) -> bool { !matches!(op, 2 | 3 | 5 | 6 | 8 | 19 | 25 | 59..=61 | 72..=74 | 78 | 107 | 108 | 113 | 161 | 180) }

/// The labels where an instruction may go. That of a call is another function.
fn targets(instr: &Instr, mut f: impl FnMut(usize)) {
    fn each(a: &Arg, f: &mut impl FnMut(usize)) {
        match a { Arg::F(l) if *l > 0 => f(*l), Arg::List(items) => items.iter().for_each(|a| each(a, f)), _ => {} }
    }
    if !matches!(instr.op, 4..=6) { instr.args.iter().for_each(|a| each(a, &mut f)); }
}

/// The registers with a value that is still needed, before and after each instruction of a function, and
/// those that its exception handlers need.
struct Liveness { before: Vec<Live>, after: Vec<Live>, handlers: Live }

/// None if it is not worth knowing.
fn liveness(m: &BeamModule, code: &[Instr], start: usize) -> Option<Liveness> {
    let end = start + code.len();
    let (mut before, mut after) = (vec![Live::default(); code.len() + 1], vec![Live::default(); code.len()]);
    // What the exception handlers of the function need is live everywhere.
    let mut handlers = Live::default();
    for _round in 0..12 {
        let mut changed = false;
        for (i, instr) in code.iter().enumerate().rev() {
            let arity = |n: usize| match instr.args.get(n) { Some(Arg::U(n)) => *n, _ => 0 };
            let (uses, defs) = effects(instr)?;
            let mut live = Live::default();
            if falls(instr.op) { live = before[i + 1]; }
            match instr.op {
                12 | 13 | 18 => live.y = 0,
                136 => live.y = live.y.checked_shl(arity(0) as u32).unwrap_or(0),
                _ => {}
            }
            let mut out = live;
            let mut jumps = Live::default();
            targets(instr, |l| {
                let pc = m.labels[l] as usize;
                let l = if pc >= start && pc < end { before[pc - start] } else if pc + 1 >= start && pc < end { before[0] } else { ALL_X };
                if matches!(instr.op, 62 | 104) { handlers.add(l.without(Live::first_x(3))); } else { jumps.add(l); }
            });
            out.add(jumps);
            out.add(handlers);
            let mut inn = live.without(defs);
            for l in [jumps, uses, handlers] { inn.add(l); }
            if matches!(instr.op, 12 | 13) { inn.y = 0; }
            changed |= inn != before[i] || out != after[i];
            (before[i], after[i]) = (inn, out);
        }
        if !changed { return Some(Liveness { before, after, handlers }); }
    }
    None
}

/// A place in a tuple or in a map.
enum Place<'a> { Field(usize), Key(&'a Arg) }

impl Place<'_> {
    /// Whether an operand is this same place, or None if it is not known. The key is also in some registers.
    fn is(&self, a: &Arg, keys: Live, literals: &[Term]) -> Option<bool> {
        let mut l = Live::default();
        l.mark(a);
        match (self, a) {
            // Tuples have a number: from 0 to read, and from 1 to change.
            (Place::Field(f), Arg::U(n)) => Some(f == n),
            (Place::Field(f), Arg::I(n)) => Some(*f as i64 == *n),
            (Place::Key(_), _) if l.meets(keys) => Some(true),
            (Place::Key(Arg::A(k)), Arg::A(n)) => Some(k == n),
            (Place::Key(Arg::I(k)), Arg::I(n)) => Some(k == n),
            (Place::Key(Arg::Lit(k)), Arg::Lit(n)) => Some(k == n || term_eq_exact(&literals[*k], &literals[*n])),
            // The other constants are no literals.
            (Place::Key(Arg::A(_) | Arg::I(_) | Arg::Lit(_)), Arg::A(_) | Arg::I(_) | Arg::Lit(_)) => Some(false),
            _ => None,
        }
    }
    /// Whether an update with these places and values gives this one a new value.
    fn is_new(&self, items: &Arg, keys: Live, literals: &[Term]) -> bool {
        let next = match self { Place::Field(f) => &Place::Field(f + 1), key => key };
        matches!(items, Arg::List(l) if l.iter().step_by(2).any(|a| next.is(a, keys, literals) == Some(true)))
    }
}

/// Whether the instruction at `pc`, that reads a place of what is in `of`, can take the value away: the
/// tuple or map is still needed, but in all the paths this place gets another value before anyone reads
/// it, as in `S#s{f = g(S#s.f)}`. The value then has one owner, and can be changed in place.
fn takes(m: &BeamModule, code: &[Instr], start: usize, live: &Liveness, pc: usize, of: &Arg, place: Place) -> bool {
    let update = |op: u8| if matches!(place, Place::Field(_)) { op == 181 } else { matches!(op, 154 | 155) };
    let mut keys = Live::default();
    if let Place::Key(k) = place { keys.mark(k); }
    // Most functions end here. A register for the key may be another one there.
    if !code[pc..].iter().any(|i| update(i.op) && (keys != Live::default() || place.is_new(&i.args[4], keys, &m.literals))) { return false; }
    // Follow the registers with the tuple or map, and those with the key.
    let mut with = Live::default();
    with.mark(of);
    // Not of a constant.
    let Some((_, defs)) = effects(&code[pc]) else { return false };
    if with == Live::default() || with.meets(defs) { return false; }
    let mut seen: HashMap<usize, (Live, Live)> = HashMap::new();
    let mut to_do = vec![(pc + 1, with, keys.without(defs))];
    while let Some((at, with, mut keys)) = to_do.pop() {
        let (Some(instr), Some(needed)) = (code.get(at), live.before.get(at)) else { return false };
        if with.meets(live.handlers) { return false; }
        let mut with = with.common(*needed);
        if with == Live::default() { continue; }
        // What is known of an instruction holds in all the paths to it.
        if let Some((w, k)) = seen.get(&at) {
            if with.without(*w) == Live::default() && k.without(keys) == Live::default() { continue; }
            with.add(*w);
            keys = keys.common(*k);
        }
        seen.insert(at, (with, keys));
        let args = &instr.args[..];
        let Some((mut uses, defs)) = effects(instr) else { return false };
        let has = |a: &Arg| { let mut l = Live::default(); l.mark(a) && l.meets(with) };
        let (mut copy, mut copy_key) = (Live::default(), Live::default());
        match instr.op {
            // Tests of its type, its size, its first element or its keys.
            57 | 58 | 156 | 159 => uses = Live::default(),
            157 if has(&args[1]) => { uses = Live::default(); uses.mark(&args[2]); }
            64 => {
                if has(&args[0]) { copy.mark(&args[1]); }
                if uses.meets(keys) { copy_key.mark(&args[1]); }
                uses = Live::default();
            }
            66 if has(&args[0]) => { if place.is(&args[1], keys, &m.literals) != Some(false) { return false; } uses = Live::default(); }
            158 if has(&args[1]) => {
                let Arg::List(items) = &args[2] else { return false };
                if items.iter().step_by(2).any(|k| place.is(k, keys, &m.literals) != Some(false)) { return false; }
                uses = Live::default();
            }
            op if update(op) && has(&args[if op == 181 { 2 } else { 1 }]) => {
                if !place.is_new(&args[4], keys, &m.literals) { return false; }
                uses = Live::default();
                uses.mark(&args[4]);
            }
            169 => keys = keys.without(uses),
            _ => {}
        }
        if uses.meets(with) { return false; }
        let mut inside = true;
        targets(instr, |l| match (m.labels[l] as usize).checked_sub(start) { Some(to) if to < code.len() => to_do.push((to, with, keys.without(defs))), _ => inside = false });
        if !inside { return false; }
        if falls(instr.op) {
            let mut next = [with.without(defs), keys.without(defs)];
            for l in &mut next {
                match instr.op {
                    12 | 13 | 18 => l.y = 0,
                    136 => { let Arg::U(n) = args[0] else { return false }; l.y = l.y.checked_shr(n as u32).unwrap_or(0); }
                    _ => {}
                }
            }
            next[0].add(copy);
            next[1].add(copy_key);
            to_do.push((at + 1, next[0], next[1]));
        }
    }
    true
}

#[derive(PartialEq, Eq, Hash)]
enum Constant { Int(i64), Atom(AtomId), Nil }

struct Translator<'a> {
    m: &'a BeamModule,
    mod_id: usize,
    code: &'a [Instr],
    out: &'a mut Compact,
    /// Registers live after the current instruction, but for those it writes.
    keep: Live,
}

impl Translator<'_> {
    fn constant(&mut self, t: Term) -> Operand {
        let key = match t { Term::Int(n) => Some(Constant::Int(n)), Term::Atom(a) => Some(Constant::Atom(a)), Term::Nil => Some(Constant::Nil), _ => None };
        if let Some(o) = key.as_ref().and_then(|k| self.out.known.get(k)) { return *o; }
        self.out.constants.push(t);
        let o = ((self.out.constants.len() - 1) as u32) << 4 | IN_K;
        if let Some(k) = key { self.out.known.insert(k, o); }
        o
    }

    /// An operand to look at, or to write to.
    fn reg(&mut self, a: &Arg) -> Option<Operand> {
        Some(match a {
            Arg::X(i) => (*i as u32) << 4 | IN_X,
            Arg::Y(i) => (*i as u32) << 4 | IN_Y,
            Arg::Lit(i) => (*i as u32) << 4 | IN_K,
            Arg::A(0) => self.constant(Term::Nil),
            Arg::A(i) => self.constant(Term::Atom(self.m.atoms[*i as usize])),
            Arg::I(n) => self.constant(Term::Int(*n)),
            Arg::U(n) => self.constant(Term::int(*n as i128)),
            Arg::BigI(b) => self.constant(Term::BigInt(b.clone())),
            _ => return None,
        })
    }

    /// An operand whose value is taken: marked when nothing needs the register afterwards.
    fn take(&mut self, a: &Arg) -> Option<Operand> {
        let o = self.reg(a)?;
        let needed = match a {
            Arg::X(i) => Live::bit(*i).is_none_or(|i| self.keep.x >> i & 1 != 0),
            Arg::Y(i) => *i >= 128 || self.keep.y >> i & 1 != 0,
            _ => true,
        };
        // Only once in each instruction: operands are translated from the last to the first.
        self.keep.mark(a);
        Some(if needed { o } else { o | LAST })
    }

    fn list(&mut self, items: &[Arg]) -> Option<u32> {
        let mut l = items.iter().rev().map(|a| self.take(a)).collect::<Option<Vec<_>>>()?;
        l.reverse();
        self.out.lists.extend(l);
        Some((self.out.lists.len() - items.len()) as u32)
    }

    /// The last pairs of `lists` go to a new map: put them in the order of the map, if all the keys are constants. A
    /// register that is taken has to be read after its other uses.
    fn in_order(&mut self, start: usize) -> bool {
        let (list, constants) = (&mut self.out.lists[start..], &self.out.constants);
        let key = |p: &(Operand, Operand)| OrdTerm::of(&constants[(p.0 >> 4) as usize]);
        let mut pairs: Vec<_> = list.chunks_exact(2).map(|p| (p[0], p[1])).collect();
        if pairs.len() > FEW || pairs.iter().any(|p| p.0 & 3 != IN_K || p.1 & LAST != 0 && list.contains(&(p.1 & !LAST))) { return false; }
        pairs.sort_by(|a, b| key(a).cmp(key(b)));
        if !pairs.is_sorted_by(|a, b| key(a) < key(b)) { return false; }
        for (to, p) in list.chunks_exact_mut(2).zip(pairs) { (to[0], to[1]) = p; }
        true
    }

    /// `to` is a label until the end.
    fn op(&self, code: Do, a: u32, b: u32, c: u32, to: usize) -> Draft { Draft { code, flag: 0, n: 0, a, b, c, to: to as u32, pc: 0 } }

    /// A guard BIF or arithmetic with the result in `dst`.
    fn bif(&mut self, f: AtomId, args: &[Arg], dst: &Arg, fail: usize) -> Option<Draft> {
        let c = self.reg(dst)?;
        let mut o = match args {
            [k, map] if f == atom::MAP_GET => { let (b, a) = (self.reg(k)?, self.reg(map)?); self.op(Do::GetMap, a, b, c, fail) }
            [x] if matches!(f, atom::IS_ATOM..=atom::LENGTH | atom::TUPLE_SIZE..=atom::BIT_SIZE | atom::NOT | atom::SUB | atom::IS_RECORD | atom::ABS..=atom::FLOOR | atom::FLOAT) => {
                let a = self.reg(x)?;
                self.op(Do::Bif1, a, 0, c, fail)
            }
            [x, y] if matches!(f, atom::ADD..=atom::GE | atom::AND | atom::OR | atom::ELEMENT | atom::IS_MAP_KEY | atom::MAP_GET | atom::DIVIDE | atom::IS_FUNCTION) => {
                let (a, b) = (self.reg(x)?, self.reg(y)?);
                let small = match &self.out.constants[..] { k if b & 3 == IN_K => match k[(b >> 4) as usize] { Term::Int(n) if n.unsigned_abs() < 1 << 31 => Some(n as i32), _ => None }, _ => None };
                match (f, small) {
                    (atom::ADD, Some(n)) => self.op(Do::AddInt, a, n as u32, c, fail),
                    (atom::SUB, Some(n)) => self.op(Do::AddInt, a, -n as u32, c, fail),
                    _ => {
                        let code = match f { atom::ADD => Do::Add, atom::SUB => Do::Sub, atom::MUL => Do::Mul, atom::BAND => Do::And, atom::BOR => Do::Or, atom::BXOR => Do::Xor, _ => Do::Bif2 };
                        self.op(code, a, b, c, fail)
                    }
                }
            }
            _ => return None,
        };
        o.n = f as u16;
        Some(o)
    }

    fn translate(&mut self, pc: usize) -> Option<Vec<Draft>> {
        let m = self.m;
        let instr = &self.code[pc];
        let args = &instr.args[..];
        let label = |n: usize| match args.get(n) { Some(Arg::F(l)) => *l, _ => 0 };
        let num = |n: usize| match args.get(n) { Some(Arg::U(n)) => *n, _ => 0 };
        let is_type = |t: &mut Self, k: &[u8]| { let a = t.reg(&args[1])?; Some(vec![t.op(Do::IsType, a, kinds(k), 0, label(0))]) };
        use kind::*;
        Some(match instr.op {
            1 | 16 | 149 | 153 | 173..=175 | 179 | 183 | 184 => vec![],
            176 => { let a = self.reg(&args[0])?; vec![self.op(Do::Seek, a, 0, 0, 0)] }
            4 => vec![self.op(Do::Call, label(1) as u32, 0, 0, 0)],
            5 => vec![self.op(Do::CallLast, label(1) as u32, 0, 0, 0)],
            6 => vec![self.op(Do::CallOnly, label(1) as u32, 0, 0, 0)],
            7 | 8 | 78 => {
                let (module, f, arity) = m.imports[num(1)];
                let mut ends = vec![];
                if instr.op == 8 { ends.push(self.op(Do::Deallocate, 0, 0, 0, 0)); }
                if instr.op != 7 { ends.push(self.op(Do::Return, 0, 0, 0, 0)); }
                if module == atom::ERLANG {
                    if arity == 0 && f == atom::SELF { ends.insert(0, self.op(Do::This, 0, 0, IN_X, 0)); return Some(ends); }
                    let regs: Vec<Arg> = (0..arity).map(Arg::X).collect();
                    if let Some(bif) = self.bif(f, &regs, &Arg::X(0), 0) {
                        ends.insert(0, bif);
                        return Some(ends);
                    }
                }
                self.out.links.push(std::cell::Cell::new(Link { version: 0, module: 0, label: 0, op: std::ptr::null(), bif: None }));
                let mut o = self.op(Do::CallExt, num(1) as u32, 0, (self.out.links.len() - 1) as u32, 0);
                (o.flag, o.n) = (match instr.op { 7 => 0, 78 => 1, _ => 2 }, arity as u16);
                // A BIF called last returns to its caller by itself.
                if instr.op == 7 { vec![o] } else { vec![o, self.op(Do::Return, 0, 0, 0, 0)] }
            }
            20 => vec![self.op(Do::Send, 0, 0, 0, 0)],
            9 if m.imports[num(0)].0 == atom::ERLANG && m.imports[num(0)].1 == atom::SELF => { let c = self.reg(&args[1])?; vec![self.op(Do::This, 0, 0, c, 0)] }
            10 | 11 | 124 | 125 => {
                let at = if instr.op <= 11 { 1 } else { 2 };
                let (module, f, arity) = m.imports[num(at)];
                if module != atom::ERLANG { return None; }
                vec![self.bif(f, &args[at + 1..at + 1 + arity], &args[at + 1 + arity], label(0))?]
            }
            12 | 13 => vec![self.op(Do::Allocate, num(0) as u32, 0, 0, 0)],
            136 => vec![self.op(Do::Trim, num(0) as u32, 0, 0, 0)],
            18 => vec![self.op(Do::Deallocate, 0, 0, 0, 0)],
            19 => vec![self.op(Do::Return, 0, 0, 0, 0)],
            172 => {
                let Arg::List(regs) = &args[0] else { return None };
                // Nothing to do right after allocate, which clears them all.
                let mut fresh = false;
                for i in self.code[..pc].iter().rev().take(260) {
                    match i.op {
                        12 | 13 => { fresh = true; break; }
                        153 => {}
                        64 if !regs.iter().any(|r| matches!((r, &i.args[1]), (Arg::Y(a), Arg::Y(b)) if a == b)) => {}
                        _ => break,
                    }
                }
                if fresh { return Some(vec![]); }
                let nil = self.constant(Term::Nil);
                regs.iter().map(|r| { let c = self.reg(r)?; Some(self.op(Do::Move, 0, nil, c, 0)) }).collect::<Option<_>>()?
            }
            23 => { let c = self.reg(&args[1])?; vec![self.op(Do::Peek, 0, 0, c, label(0))] }
            24 => vec![self.op(Do::PeekNext, 0, 0, 0, label(0))],
            21 => vec![self.op(Do::Accept, 0, 0, 0, 0)],
            39..=44 => {
                let (a, b) = (self.reg(&args[1])?, self.reg(&args[2])?);
                let code = [Do::Lt, Do::Ge, Do::EqNum, Do::NeNum, Do::Eq, Do::Ne][instr.op as usize - 39];
                if instr.op >= 43 {
                    let (a, b, k) = if a & 3 == IN_K { (b, a, &args[1]) } else { (a, b, &args[2]) };
                    if b & 3 == IN_K && a & 3 != IN_K {
                        let eq = instr.op == 43;
                        match (k, &self.out.constants[(b >> 4) as usize]) {
                            (Arg::A(_), Term::Atom(id)) => return Some(vec![self.op(if eq { Do::EqAtom } else { Do::NeAtom }, a, *id, 0, label(0))]),
                            (Arg::I(_) | Arg::U(_), Term::Int(n)) if i32::try_from(*n).is_ok() =>
                                return Some(vec![self.op(if eq { Do::EqInt } else { Do::NeInt }, a, *n as i32 as u32, 0, label(0))]),
                            _ => {}
                        }
                    }
                }
                // The register goes first: a module with many constants has some that do not fit there.
                if a & 3 == IN_K { return Some(vec![self.op(match code { Do::Lt => Do::Gt, Do::Ge => Do::Le, same => same }, b, a, 0, label(0))]); }
                vec![self.op(code, a, b, 0, label(0))]
            }
            45 => is_type(self, &[INT, BIGINT])?,
            46 => is_type(self, &[FLOAT])?,
            47 => is_type(self, &[INT, BIGINT, FLOAT])?,
            48 => is_type(self, &[ATOM])?,
            49 => is_type(self, &[PID])?,
            50 => is_type(self, &[REF, HANDLE])?,
            51 => is_type(self, &[PORT])?,
            52 => is_type(self, &[NIL])?,
            53 => { let a = self.reg(&args[1])?; vec![self.op(Do::IsBinary, a, 0, 0, label(0))] }
            55 => is_type(self, &[NIL, CONS])?,
            56 => is_type(self, &[CONS])?,
            57 => is_type(self, &[TUPLE])?,
            77 => is_type(self, &[FUN])?,
            129 => is_type(self, &[BIN])?,
            156 => is_type(self, &[MAP])?,
            115 => {
                let n = match args[2] { Arg::U(n) => n, Arg::I(n) => usize::try_from(n).ok()?, _ => return None };
                let a = self.reg(&args[1])?;
                vec![self.op(Do::IsFun, a, u32::try_from(n).ok()?, 0, label(0))]
            }
            114 => { let a = self.reg(&args[1])?; vec![self.op(Do::IsBool, a, 0, 0, label(0))] }
            58 => { let a = self.reg(&args[1])?; vec![self.op(Do::Arity, a, num(2) as u32, 0, label(0))] }
            159 => {
                let Arg::A(tag @ 1..) = &args[3] else { return None };
                let a = self.reg(&args[1])?;
                vec![self.op(Do::Tagged, a, num(2) as u32, m.atoms[*tag as usize], label(0))]
            }
            59 | 60 => {
                let Arg::List(items) = &args[2] else { return None };
                let mut cases = vec![];
                let atoms = matches!(items.first(), Some(Arg::A(_)));
                for pair in items.chunks(2) {
                    let key = match (&pair[0], atoms) {
                        (Arg::U(n), false) => *n as i64,
                        (Arg::I(n), false) => *n,
                        (Arg::A(a @ 1..), true) => m.atoms[*a as usize] as i64,
                        _ => return None,
                    };
                    let Arg::F(l) = pair[1] else { return None };
                    cases.push((key, l as u32));
                }
                cases.sort();
                self.out.selects.push(Select { atoms, keys: cases.iter().map(|c| c.0).collect(), to: cases.iter().map(|c| c.1).collect() });
                let a = self.reg(&args[0])?;
                vec![self.op(if instr.op == 59 { Do::Select } else { Do::SelectArity }, a, (self.out.selects.len() - 1) as u32, 0, label(1))]
            }
            61 => vec![self.op(Do::Jump, 0, 0, 0, label(0))],
            62 | 104 => {
                let tag = Term::CatchTag { is_try: instr.op == 104, mod_id: self.mod_id as u32, fail_pc: m.labels[label(1)] };
                let (b, c) = (self.constant(tag), self.reg(&args[0])?);
                vec![self.op(Do::Move, 0, b, c, 0)]
            }
            63 | 105 | 106 => { let (b, c) = (self.constant(Term::Nil), self.reg(&args[0])?); vec![self.op(Do::Move, 0, b, c, 0)] }
            64 => {
                let c = self.reg(&args[1])?;
                let b = self.take(&args[0])?;
                if b & !LAST == c { return Some(vec![]); }
                vec![self.op(Do::Move, 0, b, c, 0)]
            }
            // The float registers have the same values as the others. From an integer, and with the sign of zero:
            // X - 0.0 and -0.0 - X.
            96 => { let (b, c) = (self.reg(&args[0])?, self.reg(&args[1])?); vec![self.op(Do::Move, 0, b, c, 0)] }
            97 => { let (b, a, c) = (self.constant(Term::Float(0.0)), self.reg(&args[0])?, self.reg(&args[1])?); vec![self.op(Do::Sub, a, b, c, 0)] }
            98..=101 => vec![self.bif([atom::ADD, atom::SUB, atom::MUL, atom::DIVIDE][instr.op as usize - 98], &args[1..3], &args[3], 0)?],
            102 => { let (a, b, c) = (self.constant(Term::Float(-0.0)), self.reg(&args[1])?, self.reg(&args[2])?); vec![self.op(Do::Sub, a, b, c, 0)] }
            169 => { let (a, c) = (self.reg(&args[0])?, self.reg(&args[1])?); vec![self.op(Do::Swap, a, 0, c, 0)] }
            65 => { let (b, c, a) = (self.reg(&args[1])?, self.reg(&args[2])?, self.take(&args[0])?); vec![self.op(Do::GetList, a, b, c, 0)] }
            162 | 163 => {
                let (c, a) = (self.reg(&args[1])?, self.take(&args[0])?);
                vec![self.op(if instr.op == 162 { Do::GetHead } else { Do::GetTail }, a, 0, c, 0)]
            }
            66 => { let (c, a) = (self.reg(&args[2])?, self.take(&args[0])?); vec![self.op(Do::Element, a, num(1) as u32, c, 0)] }
            69 if matches!((&args[0], &args[1], &args[2], &self.code[pc + 1..]), (Arg::Y(_), Arg::X(0), Arg::X(0), [d, r, ..]) if d.op == 18 && r.op == 19) => {
                let a = self.take(&args[0])?;
                vec![self.op(Do::PutLists, a, 0, 0, 0)]
            }
            69 => { let (c, b, a) = (self.reg(&args[2])?, self.take(&args[1])?, self.take(&args[0])?); vec![self.op(Do::PutList, a, b, c, 0)] }
            164 => {
                let Arg::List(items) = &args[1] else { return None };
                let (c, b) = (self.reg(&args[0])?, self.list(items)?);
                let mut o = self.op(Do::PutTuple, 0, b, c, 0);
                o.n = u16::try_from(items.len()).ok()?;
                vec![o]
            }
            181 => {
                let Arg::List(items) = &args[4] else { return None };
                let c = self.reg(&args[3])?;
                let b = self.list(items)?;
                let a = self.take(&args[2])?;
                let mut o = self.op(Do::SetElements, a, b, c, 0);
                o.n = u16::try_from(items.len()).ok()?;
                vec![o]
            }
            171 => {
                let Arg::List(items) = &args[2] else { return None };
                let (c, b) = (self.reg(&args[1])?, self.list(items)?);
                let mut o = self.op(Do::MakeFun, num(0) as u32, b, c, 0);
                o.n = u16::try_from(items.len()).ok()?;
                vec![o]
            }
            154 | 155 => {
                let Arg::List(items) = &args[4] else { return None };
                let c = self.reg(&args[2])?;
                let b = self.list(items)?;
                let a = self.take(&args[1])?;
                let mut o = self.op(Do::PutMap, a, b, c, label(0));
                (o.flag, o.n) = (instr.op - 154, u16::try_from(items.len()).ok()?);
                if o.flag == 0 && a & 3 == IN_K && self.in_order(b as usize) { o.flag = 2; }
                // And the first register X that nothing needs from here on.
                o.flag |= ((128 - self.keep.x.leading_zeros()).min(63) as u8) << 2;
                vec![o]
            }
            158 => {
                let Arg::List(items) = &args[2] else { return None };
                let a = self.reg(&args[1])?;
                if let [k, d] = &items[..] {
                    let (b, c) = (self.reg(k)?, self.reg(d)?);
                    return Some(vec![self.op(Do::GetMap, a, b, c, label(0))]);
                }
                let l = items.iter().map(|i| self.reg(i)).collect::<Option<Vec<_>>>()?;
                self.out.lists.extend(l);
                let mut o = self.op(Do::GetMaps, a, (self.out.lists.len() - items.len()) as u32, 0, label(0));
                o.n = items.len() as u16;
                vec![o]
            }
            75 | 178 => {
                // As in the OTP loader, a call right before returning is a tail call.
                let flag = match (self.code[pc + 1].op, self.code.get(pc + 2).map(|i| i.op)) { (19, _) => 1, (18, Some(19)) => 2, _ => 0 };
                let arity = if instr.op == 75 { num(0) } else { num(1) };
                let a = if instr.op == 75 { (arity as u32) << 4 | IN_X } else { self.reg(&args[2])? };
                self.out.links.push(std::cell::Cell::new(Link { version: 0, module: 0, label: 0, op: std::ptr::null(), bif: None }));
                let mut o = self.op(Do::CallFun, a, 0, (self.out.links.len() - 1) as u32, 0);
                (o.flag, o.n) = (flag, arity as u16);
                vec![o]
            }
            177 => {
                let c = self.reg(&args[4])?;
                let mut segments = Segment::all(self.m, &args[5])?;
                // The one that grows may be given away.
                if let Some(s) = segments.first_mut() { s.last = matches!(s.value, Arg::X(_)) && self.take(&s.value)? & LAST != 0; }
                self.out.segments.push(segments);
                vec![self.op(Do::MakeBin, 0, self.out.segments.len() as u32 - 1, c, 0)]
            }
            166 | 170 => { let (c, a) = (self.reg(&args[3])?, self.take(&args[1])?); vec![self.op(Do::BinStart, a, 0, c, label(0))] }
            117 | 119 | 120 => {
                let skip = instr.op == 120;
                let (size, unit) = if skip { (&args[2], num(3)) } else { (&args[3], num(4)) };
                let flags = if skip { 0 } else { num(5) };
                let b = self.reg(size)?;
                let a = if instr.op == 119 { self.take(&args[1])? } else { self.reg(&args[1])? };
                let c = if skip { 0 } else { self.reg(&args[6])? };
                let mut o = self.op(match instr.op { 117 => Do::BinInt, 119 => Do::BinPart, _ => Do::BinSkip }, a, b, c, label(0));
                (o.flag, o.n) = (flags as u8, u16::try_from(unit).ok()?);
                vec![o]
            }
            132 if num(2) % 8 == 0 => { let a = self.reg(&args[1])?; vec![self.op(Do::BinString, a, num(2) as u32, num(3) as u32, label(0))] }
            121 => { let a = self.reg(&args[1])?; vec![self.op(Do::BinEnd, a, num(2) as u32, 0, label(0))] }
            165 => { let (c, a) = (self.reg(&args[1])?, self.take(&args[0])?); vec![self.op(Do::BinRest, a, 0, c, 0)] }
            138 => { let (c, a) = (self.reg(&args[4])?, self.reg(&args[1])?); vec![self.op(Do::BinUtf8, a, 0, c, label(0))] }
            167 => { let (c, a) = (self.reg(&args[1])?, self.reg(&args[0])?); vec![self.op(Do::BinPosition, a, 0, c, 0)] }
            168 => { let (a, b) = (self.reg(&args[0])?, self.reg(&args[1])?); vec![self.op(Do::BinSeek, a, b, 0, 0)] }
            182 => self.bs_match(args, label(0))?,
            _ => return None,
        })
    }

    /// The commands of a bs_match, each one an operation.
    fn bs_match(&mut self, args: &[Arg], fail: usize) -> Option<Vec<Draft>> {
        let (a, Arg::List(items)) = (self.reg(&args[1])?, &args[2]) else { return None };
        let mut ops: Vec<Draft> = vec![];
        let mut items = &items[..];
        while let [Arg::A(name), rest @ ..] = items {
            let name = self.m.atoms[*name as usize];
            let n = |i: usize| match rest.get(i) { Some(Arg::U(n)) => Some(*n), _ => None };
            let used = match name {
                atom::ENSURE_AT_LEAST => {
                    // One read alone finds out by itself.
                    let alone = n(1)? == 1 && rest.len() == 7 && matches!(rest[2], Arg::A(i) if self.m.atoms[i as usize] == atom::INTEGER) && n(5)? * n(6).unwrap_or(0) == n(0)?;
                    if !alone {
                        let mut o = self.op(Do::BinNeed, a, u32::try_from(n(0)?).ok()?, 0, fail);
                        o.n = u16::try_from(n(1)?).ok()?;
                        ops.push(o);
                    }
                    2
                }
                atom::ENSURE_EXACTLY => { ops.push(self.op(Do::BinEnd, a, u32::try_from(n(0)?).ok()?, 0, fail)); 1 }
                atom::SKIP => {
                    let b = self.constant(Term::Int(n(0)? as i64));
                    let mut o = self.op(Do::BinSkip, a, b, 0, fail);
                    o.n = 1;
                    ops.push(o);
                    1
                }
                atom::INTEGER | atom::BINARY => {
                    let mut flags = 0;
                    if let Arg::Lit(i) = &rest[1] {
                        for f in self.m.literals[*i].cells() {
                            match *f { Term::Atom(atom::LITTLE) => flags |= 2, Term::Atom(atom::SIGNED) => flags |= 4, Term::Atom(atom::NATIVE) => flags |= 16, _ => {} }
                        }
                    }
                    let b = self.constant(Term::Int(n(2)? as i64));
                    let c = self.reg(rest.get(4)?)?;
                    let mut o = self.op(if name == atom::INTEGER { Do::BinInt } else { Do::BinPart }, a, b, c, fail);
                    (o.flag, o.n) = (flags, u16::try_from(n(3)?).ok()?);
                    ops.push(o);
                    5
                }
                atom::GET_TAIL => { let c = self.reg(rest.get(2)?)?; ops.push(self.op(Do::BinRest, a, 0, c, 0)); 3 }
                atom::EQ_EXACT => {
                    let c = self.reg(rest.get(2)?)?;
                    ops.push(self.op(Do::BinIs, a, u32::try_from(n(1)?).ok()?, c, fail));
                    3
                }
                _ => return None,
            };
            items = rest.get(used..)?;
        }
        (items.is_empty() && !ops.is_empty()).then_some(ops)
    }
}

impl Compact {
    /// Translate the pieces of the module that are still to be.
    fn grow(&mut self, m: &BeamModule, mod_id: usize) {
        let new = &m.code[self.pieces.len()..];
        self.at.reserve_exact(new.iter().map(|p| p.len as usize).sum::<usize>().max(self.at.len() / 8));
        for piece in new {
            let (code, start) = (&m.instructions(piece)[..], piece.start as usize);
            let (mut ops, mut at) = (Vec::with_capacity(code.len()), Vec::with_capacity(code.len()));
            let live = liveness(m, code, start);
            let selects = self.selects.len();
            let mut t = Translator { m, mod_id, code, out: self, keep: Live::default() };
            for (pc, instr) in code.iter().enumerate() {
                t.keep = live.as_ref().map_or(Live { x: u128::MAX, y: u128::MAX }, |l| l.after[pc]);
                // A register it writes does not keep its old value.
                let mut defs = Live::default();
                for n in written(instr.op) { if let Some(a) = instr.args.get(*n) { defs.mark(a); } }
                if live.is_some() { t.keep = t.keep.without(defs); }
                at.push(ops.len());
                let mut done = t.translate(pc).filter(|ops| ops.iter().all(Draft::fits)).unwrap_or_else(|| vec![t.op(Do::Slow, 0, 0, 0, 0)]);
                // What another value will replace is taken away: a bit for each one.
                if let ([o], Some(l)) = (&mut done[..], &live) {
                    let args = &instr.args[..];
                    let takes = |of: &Arg, place| takes(m, code, start, l, pc, of, place) as u8;
                    match (o.code, &args[..]) {
                        (Do::Element, [of, Arg::U(n), _]) if o.a & LAST == 0 && *n > 0 => o.flag = takes(of, Place::Field(*n)),
                        (Do::GetMap | Do::GetMaps, [_, of, Arg::List(items)]) => for (i, k) in items.iter().step_by(2).take(8).enumerate() {
                            // Two keys of the same instruction may be the same one.
                            let alone = items.iter().step_by(2).enumerate().all(|(j, k1)| i == j || Place::Key(k).is(k1, Live::default(), &m.literals) == Some(false));
                            if alone { o.flag |= takes(of, Place::Key(k)) << i; }
                        },
                        (Do::GetMap, [.., k, of, _]) => o.flag = takes(of, Place::Key(k)),
                        _ => {}
                    }
                }
                ops.extend(done.into_iter().map(|o| Draft { pc: (start + pc) as u32, ..o }));
            }
            // Labels become distances. A jump to itself would be RAISES: it is left to step_proc.
            let distance = |from: usize, label: u32| match label {
                0 => RAISES,
                l => at.get((m.labels[l as usize] as usize).wrapping_sub(start)).map_or(RAISES, |to| (*to as i32 - from as i32) as u32),
            };
            for (i, o) in ops.iter_mut().enumerate() {
                o.to = distance(i, o.to);
                if let (Do::Select | Do::SelectArity, true) = (o.code, o.b as usize >= selects) {
                    for to in &mut self.selects[o.b as usize].to { *to = distance(i, *to); }
                }
            }
            shorten(&mut ops);
            // A distance that does not fit, in a function of thousands of clauses, is also left to step_proc.
            for o in &mut ops { if i16::try_from(o.to as i32).is_err() { o.to = RAISES; } }
            join(&mut ops);
            let ops: Box<[Op]> = ops.into_iter().map(Draft::pack).collect();
            let piece = self.pieces.len() as u32;
            assert!(piece < 1 << (32 - INDEX) && ops.len() < 1 << INDEX, "a module that is too large");
            self.at.extend(at.iter().map(|i| piece << INDEX | *i as u32));
            self.place(&ops, piece);
            self.pieces.push(ops);
        }
    }
}

/// A jump to a jump goes straight to where the second one goes, and one to the end of a function becomes this end.
/// To give the frame back and return is a single operation (Leave).
fn shorten(ops: &mut [Draft]) {
    for i in 1..ops.len() { if (ops[i - 1].code, ops[i].code) == (Do::Deallocate, Do::Return) { ops[i - 1].code = Do::Leave; } }
    for i in 0..ops.len() {
        // A few are enough, and there may be a circle.
        for _ in 0..4 {
            let o = ops[i];
            if o.to == RAISES { break; }
            let to = ops[(i as i32 + o.to as i32) as usize];
            match to.code {
                Do::Jump if to.to != RAISES && o.to.wrapping_add(to.to) != RAISES => ops[i].to = o.to.wrapping_add(to.to),
                Do::Return | Do::Leave | Do::CallOnly | Do::CallLast if o.code == Do::Jump => { ops[i] = to; break; }
                _ => break,
            }
        }
    }
}

/// Make the first operation of a group that is common do the work of all of it.
/// The others stay where they are, for who comes from somewhere else, and with
/// their operands, for the first one to read.
fn join(ops: &mut [Draft]) {
    for i in 0..ops.len() {
        let mut o = ops[i];
        // The ones after this are still as they were.
        let run = |from: usize, ok: &dyn Fn(&Draft) -> bool| ops[from.min(ops.len())..].iter().take(200).take_while(|o| ok(o)).count() as u16;
        let moves = |from| run(from, &|m| m.code == Do::Move);
        let elements = |from| run(from, &|e| e.code == Do::Element && e.a & !LAST == o.a & !LAST);
        let next = ops.get(i + 1).copied();
        match (o.code, next) {
            (Do::Move, _) => {
                let n = moves(i);
                let code = match ops.get(i + n as usize).map(|o| o.code) {
                    Some(Do::Call) => Do::MovesCall,
                    Some(Do::CallOnly) => Do::MovesCallOnly,
                    Some(Do::CallLast) => Do::MovesCallLast,
                    Some(Do::Return) => Do::MovesReturn,
                    Some(Do::Leave) => Do::MovesLeave,
                    _ if n > 1 => Do::Moves,
                    _ => Do::Move,
                };
                (o.code, o.n) = (code, n);
            }
            (Do::Allocate, _) => o.n = moves(i + 1),
            (Do::Element, _) => (o.code, o.n) = (Do::Elements, elements(i)),
            (Do::Arity | Do::Tagged, _) => o.n = elements(i + 1),
            (Do::IsType, Some(next)) if next.a & !LAST == o.a & !LAST => {
                if o.b == 1 << kind::CONS && next.code == Do::GetList { o.code = Do::IsList; }
                if o.b == 1 << kind::TUPLE && next.code == Do::Arity && next.to.wrapping_add(1) == o.to {
                    let n = elements(i + 2);
                    o = Draft { code: Do::Arity, flag: 1, n, b: next.b, ..o };
                }
            }
            _ => {}
        }
        ops[i] = o;
    }
}

/// Why the compact code stopped.
/// See `Vm::run`.
const ALL: u8 = 255;
const ONE: u8 = 254;
pub enum Stop {
    Slow, Yield, Done,
    /// After a single operation: the next one is in `Jit::at`.
    At,
}

impl Vm {
    /// The module, with its functions known.
    fn module(&mut self, mod_id: usize) -> &BeamModule {
        if self.modules[mod_id].labels.is_empty() { self.modules[mod_id].prepare(&mut self.atoms); }
        &self.modules[mod_id]
    }

    /// The address of a label, with its function ready to run.
    fn entry(&mut self, mod_id: usize, label: usize) -> usize {
        let pc = self.module(mod_id).labels[label];
        if pc & LATER == 0 { return pc as usize; }
        self.modules[mod_id].decode((pc & !LATER) as usize, &self.atoms);
        if self.modules[mod_id].compact.is_some() { self.compact(mod_id); }
        self.modules[mod_id].labels[label] as usize
    }

    fn compact(&mut self, mod_id: usize) -> *const Compact {
        let m = &mut self.modules[mod_id];
        if m.compact.as_ref().is_none_or(|c| c.pieces.len() < m.code.len()) {
            let mut c = m.compact.take().unwrap_or_else(|| Box::new(Compact { pieces: vec![], at: vec![], places: vec![], constants: m.literals.clone(), known: HashMap::new(),
                lists: vec![], selects: vec![], segments: vec![], links: vec![] }));
            let done = c.pieces.len();
            c.grow(m, mod_id);
            for p in &mut m.code[done..] { if !p.fixed { p.code.take(); } }
            m.compact = Some(c);
        }
        &**m.compact.as_ref().unwrap()
    }

    /// The operation where a function begins.
    #[inline]
    fn function(&mut self, mod_id: usize, label: usize) -> *const Op {
        // Nearly always all is ready.
        let m = &self.modules[mod_id];
        if let (Some(c), Some(pc)) = (&m.compact, m.labels.get(label)) {
            if pc & LATER == 0 && c.pieces.len() == m.code.len() { return c.op(*pc as usize); }
        }
        self.first_call(mod_id, label)
    }

    #[cold]
    fn first_call(&mut self, mod_id: usize, label: usize) -> *const Op {
        let pc = self.entry(mod_id, label);
        unsafe { (*self.compact(mod_id)).op(pc) }
    }

    /// Run compact code from the current instruction of a process. It stops
    /// before an instruction that step_proc has to do, with nothing of it done.
    #[inline(never)]
    fn run_compact(&mut self, idx: usize, budget: &mut usize) -> Stop { self.run::<ALL>(idx, budget, std::ptr::null()) }

    /// HOW is ALL, or ONE to do only the operation at `from`, for the machine code. With the number of an operation it is
    /// a function that only knows this one, and that does not leave the function of the program.
    #[inline(always)]
    fn run<const HOW: u8>(&mut self, idx: usize, budget: &mut usize, from: *const Op) -> Stop {
        // SAFETY: the loader and the translator give operands within the
        // registers, constants and lists; the frame has as many Y registers as
        // `allocate` says. Nothing below moves the process or its registers,
        // but for `allocate`, which updates the base.
        unsafe {
            let mut p: *mut Process = if HOW < ONE { self.jit.process } else { &mut self.procs[idx] };
            let mut mod_id = if HOW < ONE { self.jit.mod_id } else { (*p).mod_id };
            let mut code = if HOW < ONE { self.modules.get_unchecked(mod_id).compact.as_deref().unwrap_unchecked() } else { self.compact(mod_id) };
            let mut ip = if HOW != ALL { from } else { (*code).op((*p).pc) };
            let mut done = false;
            let mut bases: [*mut Term; 4] = [
                (*p).x.as_mut_ptr(),
                (*p).y_stack.as_mut_ptr().add((*p).cur_base),
                (*code).constants.as_ptr() as *mut Term,
                std::ptr::null_mut(),
            ];

            macro_rules! at { ($o:expr) => {{ let o: Operand = $o; (*bases.get_unchecked((o & 3) as usize)).byte_add((o & !15) as usize) }}; }
            macro_rules! get { ($o:expr) => { &*at!($o) }; }
            macro_rules! take_raw { ($o:expr) => {{
                let o: Operand = $o;
                let from = at!(o);
                let v = Term::load(from);
                if (*from).is_plain() {} else if o & LAST != 0 { Term::store(from, [kind::NIL as u64, 0]); } else { Term::retain(&v); }
                v
            }}; }
            macro_rules! put_raw { ($o:expr, $v:expr) => {{
                let v: Raw = $v;
                let to = at!($o);
                if (*to).is_plain() { Term::store(to, v); } else { let old = Term::load(to); Term::store(to, v); drop(Term::from_raw(old)); }
            }}; }
            macro_rules! take { ($o:expr) => { Term::from_raw(take_raw!($o)) }; }
            macro_rules! made { ($v:expr) => { Term::made(&std::mem::ManuallyDrop::new($v)) }; }
            macro_rules! put { ($o:expr, $v:expr) => {{ let v: Term = $v; put_raw!($o, v.into_raw()) }}; }
            macro_rules! stop { ($why:expr) => {{ (*p).mod_id = mod_id; (*p).pc = (*code).pc(ip, &self.modules[mod_id]); return $why; }}; }
            macro_rules! slow { () => { stop!(Stop::Slow) }; }
            macro_rules! next { () => {{ ip = ip.add(1); continue; }}; }
            macro_rules! jump { () => {{ let to = (*ip).to(); if to == RAISES { slow!(); } ip = ip.offset(to as i32 as isize); continue; }}; }
            macro_rules! test { ($ok:expr) => { if $ok { next!() } else { jump!() } }; }
            // These have no other cases, others may need step_proc.
            macro_rules! fails { ($f:expr) => {{ if matches!($f as AtomId, atom::HD..=atom::MAP_GET) { jump!() } slow!() }}; }
            // The operation may not be there after this.
            macro_rules! look { () => {{ let pc = (*code).pc(ip, &self.modules[mod_id]); ((*p).mod_id, (*p).pc) = (mod_id, pc); self.sample(mod_id, pc); return Stop::Yield; }}; }
            macro_rules! count { () => {{ *budget -= 1; if *budget == 0 { if HOW == ALL { look!() } stop!(Stop::Yield); } continue; }}; }
            macro_rules! module { ($m:expr) => {{
                let m: usize = $m;
                if m != mod_id {
                    mod_id = m;
                    code = match &self.modules[m].compact { Some(c) if c.pieces.len() == self.modules[m].code.len() => &**c, _ => self.compact(m) };
                    bases[2] = (*code).constants.as_ptr() as *mut Term;
                }
            }}; }
            // What makes a function ready to run may move the constants of this module.
            macro_rules! constants { () => { bases[2] = (*code).constants.as_ptr() as *mut Term; }; }
            // A call finds its function the first time, and remembers it in b and c.
            macro_rules! function { () => {{
                let o = &*ip;
                let mut to = o.known();
                if to.is_null() {
                    to = self.function(mod_id, o.label());
                    constants!();
                    let o = ip as *mut Op;
                    o.write_volatile((*o).with(to as u64));
                }
                to
            }}; }
            macro_rules! deallocate { () => {{
                let stack = &mut (*p).y_stack;
                let (from, to) = ((*p).cur_base, stack.len());
                stack.set_len(from);
                let start = stack.as_mut_ptr();
                for i in from..to {
                    let slot = start.add(i);
                    if !(*slot).is_plain() { std::ptr::drop_in_place(slot); }
                }
                (*p).pop_frame();
                bases[1] = start.add((*p).cur_base);
            }}; }

            // These go on from the next operation.
            macro_rules! moves { ($n:expr) => { for _ in 0..$n {
                let m = &*ip;
                let v = take_raw!(m.b);
                put_raw!(m.c, v);
                ip = ip.add(1);
            } }; }
            macro_rules! elements { ($n:expr) => { for _ in 0..$n {
                let e = &*ip;
                let Term::Tuple(t) = &mut *at!(e.a()) else { slow!() };
                let i = e.b as usize;
                if i >= t.len() { slow!(); }
                // The last one to use the tuple takes what is in it, or the last one to use the field.
                let v = if e.a() & LAST == 0 && e.flag == 0 { t[i].copy_raw() } else {
                    let v = match t.get_mut() { Some(t) => t[i].take_raw(), None => t[i].copy_raw() };
                    if e.a() & LAST != 0 { put!(e.a(), Term::Nil); }
                    v
                };
                put_raw!(e.c, v);
                ip = ip.add(1);
            } }; }
            macro_rules! get_list { ($o:expr) => {{
                let o: &Op = $o;
                let Term::Cons(c) = get!(o.a()) else { slow!() };
                let (h, t) = if o.a() & LAST != 0 {
                    // The last owner of the cell takes what is in it.
                    let Term::Cons(c) = take!(o.a()) else { unreachable!() };
                    c.pop()
                } else { c.split() };
                put_raw!(o.b, h);
                put_raw!(o.c, t);
                next!()
            }}; }
            macro_rules! call { () => {{ (*p).cp = Return::to(mod_id, (*ip).pc() + 1); ip = function!(); count!() }}; }
            macro_rules! ret { () => {{
                let Some((m, pc)) = (*p).cp.take().map(Return::at) else { stop!(Stop::Done) };
                module!(m);
                ip = (*code).op(pc);
                continue;
            }}; }
            macro_rules! bif2 { () => {{ let o = &*ip; let Some(v) = made!(kylix_bif::guard_bif2(o.n as AtomId, get!(o.a()), get!(o.b))) else { fails!(o.n) }; put_raw!(o.c, v); next!() }}; }
            // Small integers; anything else is left to the BIF.
            macro_rules! ints { ($o:expr, |$a:ident, $b:ident| $v:expr) => {{
                if let (Term::Int($a), Term::Int($b)) = (get!($o.a()), get!($o.b)) { if let Some(v) = $v { put_raw!($o.c, [kind::INT as u64, v as u64]); next!() } }
                bif2!()
            }}; }

            // The BIF owns its arguments. Without a result it gives them back, for step_proc to call it.
            macro_rules! direct { ($bif:expr, $arity:expr) => {{
                let n: usize = $arity;
                let mut args = [const { std::mem::MaybeUninit::<Term>::uninit() }; 4];
                for i in 0..n {
                    let from = bases[0].add(i);
                    Term::store_whole(args[i].as_mut_ptr(), Term::load(from));
                    Term::store(from, [kind::NIL as u64, 0]);
                }
                let args = std::slice::from_raw_parts_mut(args.as_mut_ptr() as *mut Term, n);
                let result = made!($bif(self, idx, args));
                // The table of processes may have moved.
                p = &mut self.procs[idx];
                constants!();
                match result {
                    Some(v) => {
                        for a in args { std::ptr::drop_in_place(a); }
                        put_raw!(IN_X, v);
                    }
                    None => {
                        for i in 0..n { Term::store(bases[0].add(i), Term::load(&args[i])); }
                        slow!()
                    }
                }
            }}; }

            loop {
                if HOW != ALL && std::mem::replace(&mut done, true) { (*p).mod_id = mod_id; self.jit.at = ip; return Stop::At; }
                let o = &*ip;
                // SAFETY: the number of an operation.
                let this = if HOW < ONE { std::mem::transmute::<u8, Do>(HOW) } else { o.code };
                match this {
                    Do::Native if HOW != ALL => slow!(),
                    Do::Native => {
                        (self.jit.idx, self.jit.process) = (idx, p);
                        let to = jit::kx_enter(bases[0], bases[1], p, *budget as u64, self, 0, o.native());
                        *budget = self.jit.budget as usize;
                        if to.is_null() { return self.jit.stop.take().unwrap_or(Stop::Slow); }
                        p = &mut self.procs[idx];
                        bases[1] = (*p).y_stack.as_mut_ptr().add((*p).cur_base);
                        module!((*p).mod_id);
                        constants!();
                        ip = to;
                        if *budget == 0 { look!() }
                        continue;
                    }
                    Do::Slow => slow!(),
                    Do::Move => { let v = take_raw!(o.b); put_raw!(o.c, v); next!() }
                    Do::Moves => { moves!(o.n); continue; }
                    Do::MovesCall => { moves!(o.n); call!() }
                    Do::MovesCallOnly => { moves!(o.n); ip = function!(); count!() }
                    Do::MovesCallLast => { moves!(o.n); deallocate!(); ip = function!(); count!() }
                    Do::MovesReturn => { moves!(o.n); ret!() }
                    Do::MovesLeave => { moves!(o.n); deallocate!(); ret!() }
                    Do::Leave => { deallocate!(); ret!() }
                    Do::Element | Do::Elements => { elements!(o.n.max(1)); continue; }
                    Do::Swap => { std::ptr::swap(at!(o.a()), at!(o.c)); next!() }
                    Do::IsType => test!(o.b >> get!(o.a()).kind() & 1 != 0),
                    Do::IsBool => test!(matches!(get!(o.a()), Term::Atom(atom::TRUE | atom::FALSE))),
                    Do::IsFun => test!(matches!(get!(o.a()), Term::Fun(f) if f.arity() == o.b as usize)),
                    Do::IsBinary => test!(matches!(get!(o.a()), Term::Bin(b) if b.bit_len() % 8 == 0)),
                    Do::Arity => {
                        if !matches!(get!(o.a()), Term::Tuple(t) if t.len() == o.b as usize) { jump!() }
                        ip = ip.add(1 + o.flag as usize);
                        elements!(o.n);
                        continue;
                    }
                    Do::Tagged => {
                        if !matches!(get!(o.a()), Term::Tuple(t) if t.len() == o.b as usize && matches!(t.first(), Some(Term::Atom(a)) if *a == o.c)) { jump!() }
                        ip = ip.add(1);
                        elements!(o.n);
                        continue;
                    }
                    Do::IsList => {
                        if !matches!(get!(o.a()), Term::Cons(_)) { jump!() }
                        ip = ip.add(1);
                        get_list!(&*ip)
                    }
                    Do::EqAtom => test!(matches!(get!(o.a()), Term::Atom(a) if *a == o.b)),
                    Do::NeAtom => test!(!matches!(get!(o.a()), Term::Atom(a) if *a == o.b)),
                    Do::EqInt => test!(matches!(get!(o.a()), Term::Int(n) if *n == o.b as i32 as i64)),
                    Do::NeInt => test!(!matches!(get!(o.a()), Term::Int(n) if *n == o.b as i32 as i64)),
                    Do::Eq => test!(get!(o.a()).equals(get!(o.b))),
                    Do::Ne => test!(!get!(o.a()).equals(get!(o.b))),
                    Do::Lt => test!(match (get!(o.a()), get!(o.b)) { (Term::Int(a), Term::Int(b)) => a < b, (a, b) => term_cmp(a, b, false) == Ordering::Less }),
                    Do::Gt => test!(match (get!(o.a()), get!(o.b)) { (Term::Int(a), Term::Int(b)) => a > b, (a, b) => term_cmp(a, b, false) == Ordering::Greater }),
                    Do::Le => test!(match (get!(o.a()), get!(o.b)) { (Term::Int(a), Term::Int(b)) => a <= b, (a, b) => term_cmp(a, b, false) != Ordering::Greater }),
                    Do::Ge => test!(match (get!(o.a()), get!(o.b)) { (Term::Int(a), Term::Int(b)) => a >= b, (a, b) => term_cmp(a, b, false) != Ordering::Less }),
                    Do::EqNum => test!(term_eq_arith(get!(o.a()), get!(o.b))),
                    Do::NeNum => test!(!term_eq_arith(get!(o.a()), get!(o.b))),
                    Do::Jump => jump!(),
                    Do::Select | Do::SelectArity => {
                        let s = (&(*code).selects).get_unchecked(o.b as usize);
                        let key = match get!(o.a()) {
                            Term::Int(n) if !s.atoms && this == Do::Select => *n,
                            Term::Atom(a) if s.atoms => *a as i64,
                            Term::Tuple(t) if this == Do::SelectArity => t.len() as i64,
                            _ => jump!(),
                        };
                        let at = if s.keys.len() <= 8 { s.keys.iter().position(|k| *k == key) } else { s.keys.binary_search(&key).ok() };
                        match at { Some(i) => { let to = *s.to.get_unchecked(i); if to == RAISES { slow!() } ip = ip.offset(to as i32 as isize); continue; } None => jump!() }
                    }
                    Do::Call => call!(),
                    Do::CallOnly => { ip = function!(); count!() }
                    Do::CallLast => { deallocate!(); ip = function!(); count!() }
                    Do::CallExt => {
                        let mut l = (&(*code).links).get_unchecked(o.c as usize).get();
                        if HOW < ONE && (l.version != self.code_version || l.bif.is_none()) { slow!(); }
                        if l.version != self.code_version {
                            let (m, f, arity) = self.modules[mod_id].imports[o.a() as usize];
                            let (native, bif) = self.find_bif((m, f, arity));
                            l = Link { version: self.code_version, module: 0, label: 0, op: std::ptr::null(), bif };
                            let found = if native { None } else { self.resolve_export(m, f, arity) };
                            if let Some((id, label)) = found {
                                l.module = id as u32;
                                l.op = self.function(id, label);
                                constants!();
                            } else if !native && self.mod_by_name.get(&m).is_none() {
                                // It may be loaded later.
                                l.version = 0;
                            }
                            (&(*code).links).get_unchecked(o.c as usize).set(l);
                        }
                        if let Some(bif) = l.bif {
                            direct!(bif, o.n as usize);
                            if o.flag == 2 { deallocate!(); }
                            next!()
                        }
                        if l.op.is_null() { slow!(); }
                        match o.flag { 0 => (*p).cp = Return::to(mod_id, o.b as usize + 1), 1 => {} _ => deallocate!() }
                        module!(l.module as usize);
                        ip = l.op;
                        count!()
                    }
                    Do::Send => { direct!(kylix_bif::send as kylix_bif::Direct, 2); next!() }
                    Do::CallFun => {
                        let Term::Fun(f) = get!(o.a()) else { slow!() };
                        let (to, entry_label, arity, env) = match &**f {
                            FunVal::Local { code: to, entry_label, arity, env, .. } => (to, entry_label, arity, &env[..]),
                            FunVal::Export { module, func, arity } => {
                                if *arity != o.n as usize { slow!(); }
                                // The link remembers the last fun of this kind that was called here, and its BIF.
                                let (m, f, arity) = (*module, *func, *arity);
                                let which = (m as u64) << 32 | f as u64;
                                let mut l = (&(*code).links).get_unchecked(o.c as usize).get();
                                if l.version != self.code_version || l.label != 0 || l.op as u64 != which {
                                    let native = kylix_bif::is_native(self, m, f, arity);
                                    l = Link { version: self.code_version, module: native as u32, label: 0, op: which as *const Op, bif: None };
                                    if native { l.bif = kylix_bif::direct(self.atoms.get(m), self.atoms.get(f), arity); }
                                    (&(*code).links).get_unchecked(o.c as usize).set(l);
                                }
                                if let Some(bif) = l.bif { direct!(bif, arity); next!() }
                                if l.module != 0 { slow!(); }
                                let (module, func, arity) = (&m, &f, &arity);
                                let Some((to, label)) = self.resolve_export(*module, *func, *arity) else { slow!() };
                                let entry = self.function(to, label);
                                constants!();
                                match o.flag { 0 => (*p).cp = Return::to(mod_id, o.b as usize + 1), 1 => {} _ => deallocate!() }
                                module!(to);
                                ip = entry;
                                count!()
                            }
                            FunVal::Unknown { .. } => slow!(),
                        };
                        if *arity != o.n as usize { slow!(); }
                        let (to, entry_label, arity) = (*to, *entry_label, *arity);
                        let mut l = (&(*code).links).get_unchecked(o.c as usize).get();
                        let known = l.version == self.code_version && l.module == to as u32 && l.label == entry_label as u32;
                        if !known && self.modules[to].gone() { slow!(); }
                        if !env.is_empty() {
                            // The environment may go where the fun was.
                            let _keep = f.clone();
                            for (i, v) in env.iter().enumerate() { put_raw!(((arity + i) as u32) << 4 | IN_X, v.copy_raw()); }
                        }
                        if !known {
                            l = Link { version: self.code_version, module: to as u32, label: entry_label as u32, op: self.function(to, entry_label), bif: None };
                            constants!();
                            (&(*code).links).get_unchecked(o.c as usize).set(l);
                        }
                        match o.flag { 0 => (*p).cp = Return::to(mod_id, o.b as usize + 1), 1 => {} _ => deallocate!() }
                        module!(to);
                        ip = l.op;
                        count!()
                    }
                    Do::Return => ret!(),
                    Do::Allocate => {
                        let n = o.a() as usize;
                        (*p).push_frame(n);
                        let stack = &mut (*p).y_stack;
                        let base = stack.len();
                        if stack.capacity() - base < n { stack.reserve(n.max(8)); }
                        let start = stack.as_mut_ptr().add(base);
                        for i in 0..n { std::ptr::write(start.add(i), Term::Nil); }
                        stack.set_len(base + n);
                        bases[1] = start;
                        ip = ip.add(1);
                        moves!(o.n);
                        continue;
                    }
                    Do::Deallocate => { deallocate!(); next!() }
                    Do::Trim => {
                        let n = o.a() as usize;
                        let stack = &mut (*p).y_stack;
                        stack.drain((*p).cur_base..(*p).cur_base + n);
                        (*p).cur_size -= n;
                        next!()
                    }
                    Do::GetList => get_list!(o),
                    Do::GetHead | Do::GetTail => {
                        let Term::Cons(c) = get!(o.a()) else { slow!() };
                        let v = if this == Do::GetHead { c.head() } else { c.tail() };
                        if o.a() & LAST != 0 { put!(o.a(), Term::Nil); }
                        put!(o.c, v);
                        next!()
                    }
                    // [Y | X0], deallocate and return, for as long as it returns to this same place:
                    // the stack of a function such as map becomes its list.
                    Do::PutLists => {
                        let mut l = take_raw!(IN_X | LAST);
                        let to = loop {
                            let h = take_raw!(o.a());
                            l = list::cons(h, l).raw();
                            deallocate!();
                            match (*p).cp.map(Return::at) {
                                Some((m, pc)) if m == mod_id && (*code).op(pc) == ip && *budget > 1 => *budget -= 1,
                                to => break to,
                            }
                        };
                        put_raw!(IN_X, l);
                        (*p).cp = None;
                        let Some((m, pc)) = to else { stop!(Stop::Done) };
                        module!(m);
                        ip = (*code).op(pc);
                        if *budget <= 1 { count!() }
                        continue;
                    }
                    Do::PutList => { let (h, t) = (take_raw!(o.a()), take_raw!(o.b)); put_raw!(o.c, list::cons(h, t).raw()); next!() }
                    Do::PutTuple => {
                        let items = (*code).lists.as_ptr().add(o.b as usize);
                        let t = Tuple::with_raw(o.n as usize, |i| take_raw!(*items.add(i)));
                        put!(o.c, Term::Tuple(t));
                        next!()
                    }
                    Do::SetElements => {
                        if !matches!(get!(o.a()), Term::Tuple(_)) { slow!(); }
                        let items = (*code).lists.as_ptr().add(o.b as usize);
                        let mut tuple = take_raw!(o.a());
                        let Term::Tuple(t) = &mut *(&raw mut tuple as *mut Term) else { unreachable!() };
                        let elements = t.make_mut();
                        let mut i = 0;
                        while i < o.n as usize {
                            let Term::Int(at) = get!(*items.add(i)) else { unreachable!() };
                            let to: *mut Term = &mut elements[*at as usize - 1];
                            let v = take_raw!(*items.add(i + 1));
                            if (*to).is_plain() { Term::store(to, v); } else { let old = Term::load(to); Term::store(to, v); drop(Term::from_raw(old)); }
                            i += 2;
                        }
                        put_raw!(o.c, tuple);
                        next!()
                    }
                    Do::MakeFun => {
                        let m = &self.modules[mod_id];
                        let f = &m.lambdas[o.a() as usize];
                        let items = (*code).lists.as_ptr().add(o.b as usize);
                        let env = (0..o.n as usize).map(|i| take!(*items.add(i))).collect();
                        let fun = FunVal::Local { module: m.name, code: mod_id, entry_label: f.label, arity: f.arity.saturating_sub(f.num_free), env };
                        put!(o.c, Term::Fun(Rc::new(fun)));
                        next!()
                    }
                    Do::PutMap => {
                        let Term::Map(m) = get!(o.a()) else { slow!() };
                        let items = (*code).lists.as_ptr().add(o.b as usize);
                        let (n, how) = (o.n as usize, o.flag & 3);
                        if how == 2 && m.is_empty() {
                            let mut few: Vec<Entry> = Vec::with_capacity(n / 2);
                            for i in 0..n / 2 { few.as_mut_ptr().add(i).write((OrdTerm(take!(*items.add(2 * i))), take!(*items.add(2 * i + 1)))); }
                            few.set_len(n / 2);
                            put!(o.c, Term::Map(Rc::new(TermMap::Few(few))));
                            next!()
                        }
                        if how == 1 && !(0..n).step_by(2).all(|i| m.contains_key(OrdTerm::of(get!(*items.add(i))))) { slow!(); }
                        let Term::Map(mut m) = take!(o.a()) else { unreachable!() };
                        if Rc::strong_count(&m) > 1 {
                            // A function that was called may have left it in a register that nobody reads any more: it
                            // is not another owner.
                            for i in (o.flag >> 2) as usize..8 {
                                let old = bases[0].add(i);
                                if matches!(&*old, Term::Map(other) if Rc::ptr_eq(other, &m)) { *old = Term::Nil; }
                            }
                        }
                        let mut pairs = (0..n).step_by(2).map(|i| (OrdTerm(take!(*items.add(i))), take!(*items.add(i + 1))));
                        if m.is_empty() && n > 2 { m = Rc::new(pairs.collect()); } else {
                            let map = Rc::make_mut(&mut m);
                            for (k, v) in pairs.by_ref() { map.insert(k, v); }
                        }
                        put!(o.c, Term::Map(m));
                        next!()
                    }
                    Do::GetMap => {
                        let Term::Map(m) = get!(o.a()) else { jump!() };
                        let v = if o.flag == 0 { m.get(OrdTerm::of(get!(o.b))).map(Term::copy) } else {
                            let Term::Map(m) = &mut *at!(o.a()) else { unreachable!() };
                            TermMap::take(m, OrdTerm::of(get!(o.b)))
                        };
                        let Some(v) = v else { jump!() };
                        put!(o.c, v);
                        next!()
                    }
                    Do::GetMaps => {
                        let Term::Map(m) = get!(o.a()) else { jump!() };
                        let items = (*code).lists.as_ptr().add(o.b as usize);
                        // Nearly always there are few: these need no memory of their own.
                        let n = o.n as usize / 2;
                        let (mut few, mut many) = ([const { std::mem::MaybeUninit::<Raw>::uninit() }; 8], vec![]);
                        let values = if n <= 8 { &mut few[..n] } else { many.resize(n, std::mem::MaybeUninit::uninit()); &mut many[..] };
                        let mut found = 0;
                        while found < n {
                            let Some(v) = m.get(OrdTerm::of(get!(*items.add(2 * found)))) else { break };
                            values[found].write(v.copy_raw());
                            found += 1;
                        }
                        if found < n {
                            for v in &values[..found] { drop(Term::from_raw(v.assume_init())); }
                            jump!()
                        }
                        if o.flag != 0 {
                            let Term::Map(m) = &mut *at!(o.a()) else { unreachable!() };
                            for (i, v) in values.iter_mut().enumerate().take(8) {
                                if o.flag >> i & 1 != 0 { drop(Term::from_raw(v.assume_init())); v.write(TermMap::take(m, OrdTerm::of(get!(*items.add(2 * i)))).unwrap().into_raw()); }
                            }
                        }
                        for (i, v) in values.iter().enumerate() { put_raw!(*items.add(2 * i + 1), v.assume_init()); }
                        next!()
                    }
                    Do::Add | Do::Sub => {
                        let v = match (get!(o.a()), get!(o.b)) {
                            (Term::Int(a), Term::Int(b)) => match if this == Do::Add { a.checked_add(*b) } else { a.checked_sub(*b) } { Some(v) => [kind::INT as u64, v as u64], None => slow!() },
                            (Term::Float(a), Term::Float(b)) => {
                                let v = if this == Do::Add { a + b } else { a - b };
                                if !v.is_finite() { slow!(); }
                                [kind::FLOAT as u64, v.to_bits()]
                            }
                            _ => slow!(),
                        };
                        put_raw!(o.c, v);
                        next!()
                    }
                    Do::Bif1 => { let Some(v) = made!(kylix_bif::guard_bif1(o.n as AtomId, get!(o.a()))) else { fails!(o.n) }; put_raw!(o.c, v); next!() }
                    Do::Bif2 => bif2!(),
                    Do::Mul => ints!(o, |a, b| a.checked_mul(*b)),
                    Do::And => ints!(o, |a, b| Some(a & b)),
                    Do::Or => ints!(o, |a, b| Some(a | b)),
                    Do::Xor => ints!(o, |a, b| Some(a ^ b)),
                    Do::AddInt => {
                        let n = o.b as i32;
                        let v = match get!(o.a()) {
                            Term::Int(a) => match a.checked_add(n as i64) { Some(v) => [kind::INT as u64, v as u64], None => slow!() },
                            Term::Float(a) => [kind::FLOAT as u64, (a + n as f64).to_bits()],
                            _ => slow!(),
                        };
                        put_raw!(o.c, v);
                        next!()
                    }
                    Do::This => { put!(o.c, Term::Pid((*p).pid)); next!() }
                    Do::Seek => { if matches!(get!(o.a()), Term::Ref(r) if *r == (*p).mark.0) { (*p).recv_pos = (*p).mark.1; } next!() }
                    Do::Peek => {
                        let Some(msg) = (&(*p).mailbox).get((*p).recv_pos) else { jump!() };
                        let msg = msg.clone();
                        put!(o.c, msg);
                        next!()
                    }
                    // With many messages others run before the end.
                    Do::PeekNext => { (*p).recv_pos += 1; ip = ip.offset(o.to() as i32 as isize); count!() }
                    Do::Accept => {
                        let at = std::mem::take(&mut (*p).recv_pos);
                        (*p).accept(at);
                        (*p).recv_deadline = None;
                        next!()
                    }
                    Do::MakeBin => {
                        let list = (&(*code).segments).get_unchecked(o.b as usize);
                        let Ok(bin) = self.exec_bs_create_bin(idx, mod_id, list) else { slow!() };
                        put!(o.c, Term::Bin(bin));
                        next!()
                    }
                    Do::BinStart => {
                        match get!(o.a()) {
                            Term::MatchCtx(_) => { let v = take!(o.a()); put!(o.c, v); next!() }
                            Term::Bin(_) => {
                                let Term::Bin(bin) = take!(o.a()) else { unreachable!() };
                                put!(o.c, Term::MatchCtx(Rc::new(RefCell::new(BinMatchCtx { bin, bit_pos: 0 }))));
                                next!()
                            }
                            _ => jump!(),
                        }
                    }
                    Do::BinInt | Do::BinPart | Do::BinSkip => {
                        let Term::MatchCtx(c) = get!(o.a()) else { slow!() };
                        let mut c = c.borrow_mut();
                        let left = c.bin.bit_len() - c.bit_pos;
                        let bits = match get!(o.b) {
                            Term::Int(n) if *n >= 0 => match (*n as usize).checked_mul(o.n as usize) { Some(bits) if bits <= left => bits, _ => jump!() },
                            Term::Atom(atom::ALL) if this == Do::BinPart && left % (o.n as usize).max(1) == 0 => left,
                            _ => jump!(),
                        };
                        let at = c.bit_pos;
                        if this == Do::BinInt {
                            let start = c.bin.bit_offset() + at;
                            let v = if bits == 8 && start % 8 == 0 && o.flag & 4 == 0 { [kind::INT as u64, (&c.bin.bytes())[start / 8] as u64] }
                                else { match made!(bs_read_int(&c.bin, at, bits, o.flag & 0x12 != 0, o.flag & 4 != 0)) { Some(v) => v, None => jump!() } };
                            c.bit_pos = at + bits;
                            drop(c);
                            put_raw!(o.c, v);
                        } else {
                            c.bit_pos = at + bits;
                            if this == Do::BinPart {
                                let part = if o.a() & LAST == 0 { c.bin.part(at, bits) } else {
                                    drop(c);
                                    let Term::MatchCtx(c) = take!(o.a()) else { unreachable!() };
                                    match Rc::try_unwrap(c) { Ok(c) => c.into_inner().bin.into_part(at, bits), Err(c) => c.borrow().bin.part(at, bits) }
                                };
                                put!(o.c, Term::Bin(part));
                            }
                        }
                        next!()
                    }
                    Do::BinString => {
                        let Term::MatchCtx(c) = get!(o.a()) else { slow!() };
                        let mut c = c.borrow_mut();
                        let (n, start) = (o.b as usize, c.bin.bit_offset() + c.bit_pos);
                        if c.bin.bit_len() - c.bit_pos < n { jump!() }
                        if start % 8 != 0 { slow!(); }
                        let text = &(&self.modules[mod_id].strings)[o.c as usize..o.c as usize + n / 8];
                        if (&c.bin.bytes())[start / 8..(start + n) / 8] != *text { jump!() }
                        c.bit_pos += n;
                        next!()
                    }
                    Do::BinEnd => test!(matches!(get!(o.a()), Term::MatchCtx(c) if { let c = c.borrow(); c.bin.bit_len() - c.bit_pos == o.b as usize })),
                    Do::BinRest => {
                        let Term::MatchCtx(c) = get!(o.a()) else { slow!() };
                        let c = c.borrow();
                        let rest = c.bin.part(c.bit_pos, c.bin.bit_len() - c.bit_pos);
                        drop(c);
                        put!(o.c, Term::Bin(rest));
                        next!()
                    }
                    Do::BinUtf8 => {
                        let Term::MatchCtx(c) = get!(o.a()) else { slow!() };
                        let Some(v) = bs_read_utf8(&mut c.borrow_mut()) else { jump!() };
                        put!(o.c, Term::Int(v as i64));
                        next!()
                    }
                    Do::BinNeed => test!(matches!(get!(o.a()), Term::MatchCtx(c) if {
                        let c = c.borrow();
                        (c.bin.bit_len() - c.bit_pos).checked_sub(o.b as usize).is_some_and(|more| if o.n == 8 { more % 8 == 0 } else { more % (o.n as usize).max(1) == 0 })
                    })),
                    Do::BinIs => test!(matches!(get!(o.a()), Term::MatchCtx(c) if {
                        let mut c = c.borrow_mut();
                        let n = o.b as usize;
                        let same = n <= c.bin.bit_len() - c.bit_pos && bs_read_int(&c.bin, c.bit_pos, n, false, false).is_some_and(|v| term_eq_exact(&v, get!(o.c)));
                        if same { c.bit_pos += n; }
                        same
                    })),
                    Do::BinPosition => { let Term::MatchCtx(c) = get!(o.a()) else { slow!() }; let at = c.borrow().bit_pos as i64; put!(o.c, Term::Int(at)); next!() }
                    Do::BinSeek => {
                        let (Term::MatchCtx(c), Term::Int(n)) = (get!(o.a()), get!(o.b)) else { slow!() };
                        c.borrow_mut().bit_pos = *n as usize;
                        next!()
                    }
                }
            }
        }
    }
}

enum StepOutcome {
    Yield,
    Waiting,
    Done(Term),
    UncaughtExc(Exc),
}

// ============================================================================
// 7. Bit-Level Binary Writer & Reader Helpers
// ============================================================================

// ============================================================================
// 6b. Machine code for the functions that run most (copy-and-patch)
// ============================================================================

/// The code of a function is made of ready pieces, one for each operation (`stencils`), which rustc made when the VM
/// was compiled. They are copied one after the other, and the holes in them are filled: registers, constants, and where
/// to go. A piece only knows the common case. For anything else it calls the interpreter (`kx_one`), which does this
/// operation and gives control back, or leaves for it. All the state is where the interpreter has it, so that one can
/// take the place of the other between any two operations.
///
/// For another processor there is none.
#[cfg(not(target_arch = "x86_64"))]
mod jit {
    use super::*;
    pub struct Jit { pub wait: usize, pub eager: bool, pub idx: usize, pub process: *mut Process, pub mod_id: usize, pub budget: u64, pub at: *const Op, pub stop: Option<Stop> }
    impl Default for Jit { fn default() -> Self { Jit { wait: usize::MAX, eager: false, idx: 0, process: std::ptr::null_mut(), mod_id: 0, budget: 0, at: std::ptr::null(), stop: None } } }
    impl Op { pub fn native(&self) -> usize { unreachable!() } }
    pub unsafe fn kx_enter(_: *mut Term, _: *mut Term, _: *mut Process, _: u64, _: *mut Vm, _: u64, _: usize) -> *const Op { unreachable!() }
    impl Jit { pub fn next(&mut self) -> usize { usize::MAX } }
    impl Vm { pub fn sample(&mut self, _: usize, _: usize) {} }
}

#[cfg(target_arch = "x86_64")]
mod jit {
    use super::*;

    /// A piece of machine code. All have the same arguments, that stay in the same registers from one to the next:
    /// X and Y registers, the process, the reductions left, the VM, and one that only some use. The others are free for
    /// each piece: `kx_enter` saves for all of them what Rust wants to find again. The first four arguments, that have
    /// no value, are only for the others to be where they are for a C function.
    #[cfg(stencils)]
    pub type Code = unsafe extern "rust-preserve-none" fn(Free, Free, Free, Free, *mut Term, *mut Term, *mut Process, u64, *mut Vm, u64) -> *const Op;
    #[cfg(stencils)]
    type Free = std::mem::MaybeUninit<u64>;
    #[cfg(not(stencils))]
    pub type Code = *const u8;

    /// What boot/kylix_stencils.erl made. It is empty in the first VM, which runs that program.
    #[cfg(not(stencils))]
    static BLOB: &[u8] = include_bytes!("../build/stencils.bin");
    #[cfg(stencils)]
    static BLOB: &[u8] = &[];

    /// A function with machine code. Its operations are a copy: in the others, those where it starts and where a call
    /// returns to it are now `Do::Native`.
    pub struct Piece { pub ops: Box<[Op]>, pub mod_id: usize, at: Box<[u32]>, base: usize, _constants: Vec<Term> }

    #[derive(Clone, Copy, PartialEq)]
    enum Hole { Number(u8), Wide(u8), Rows, Next, Fail, Slow, Address(usize) }

    struct Stencil { code: &'static [u8], holes: Vec<(u16, u8, Hole, i32)> }

    struct Tables { families: HashMap<&'static str, Vec<u16>>, stencils: Vec<Stencil> }

    pub struct Jit {
        tables: Option<Tables>,
        tried: bool,
        log: bool,
        /// For the tests: the turns are short and all that is seen gets machine code.
        pub eager: bool,
        /// Calls until the next look at what runs, and a number that makes them vary: a program that repeats itself
        /// would be seen always at the same place.
        pub wait: usize, vary: u32,
        /// Functions seen at one of those looks, and how many times. After so many it gets machine code, which
        /// takes the place of something else: with little memory, only what runs a lot is worth it.
        after: u8,
        seen: HashMap<(usize, u32), u8>,
        pub pieces: Vec<Piece>,
        /// What is used of the region, also by the first ones, that always stay.
        pub region: usize, used: usize, first: usize, size: usize,
        /// Functions that had no room in it.
        refused: usize,
        ends: Ends,
        /// The shared pieces that are there, and where.
        shared: HashMap<Shared, usize>,
        // What goes from the interpreter to the code and back.
        pub idx: usize,
        pub process: *mut Process,
        pub mod_id: usize,
        pub budget: u64,
        pub y: *mut Term,
        pub at: *const Op,
        pub stop: Option<Stop>,
    }

    impl Default for Jit {
        fn default() -> Self {
            Jit { tables: None, tried: false, log: false, eager: false, wait: 1000, vary: 1, seen: HashMap::new(), pieces: vec![], region: 0, used: 0, first: 0, size: 0, refused: 0, ends: Ends::default(), shared: HashMap::new(), after: 2,
                idx: 0, process: std::ptr::null_mut(), mod_id: 0, budget: 0, y: std::ptr::null_mut(), at: std::ptr::null(), stop: None }
        }
    }

    extern "C" {
        fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
        fn mprotect(addr: *mut u8, len: usize, prot: i32) -> i32;
        fn kx_release();
        fn kx_cons();
        fn kx_tuple();
        fn kx_split();
        fn kx_uncons();
        fn kx_one();
    }
    #[allow(improper_ctypes)]
    extern "sysv64" { pub fn kx_enter(x: *mut Term, y: *mut Term, p: *mut Process, budget: u64, vm: *mut Vm, z: u64, code: usize) -> *const Op; }

    // Called by the pieces with a term in r10 and r11, or the two words of a cell. They keep every other register, but
    // kx_cons r12 to r14, so
    // that the common case of a piece has nothing to save. And they align the stack: it is right for the pieces that
    // are called by others, and not for those that are one after the other, since `kx_enter`.
    #[cfg(not(stencils))]
    std::arch::global_asm!(
        ".globl kx_release", "kx_release:",
        "cmp r10b, 8", "jne 2f",
        "mov r10d, r11d", "shl r10, 4", "add r10, [rip + {table}]",
        "cmp dword ptr [r10], 1", "jbe 1f", "dec dword ptr [r10]", "ret",
        "1: mov r10d, 8", "jmp 3f",
        "2: cmp dword ptr [r11], 1", "jbe 3f", "dec dword ptr [r11]", "ret",
        "3: push rbp", "mov rbp, rsp", "push rax", "push rcx", "push rdx", "push rsi", "push rdi", "push r8", "push r9",
        "and rsp, -16", "mov rdi, r10", "mov rsi, r11", "call {release}", "lea rsp, [rbp - 56]",
        "pop r9", "pop r8", "pop rdi", "pop rsi", "pop rdx", "pop rcx", "pop rax", "pop rbp", "ret",
        // Most of the elements go to a piece that has room, and that nobody else has: list::cons without its other cases.
        ".globl kx_cons", "kx_cons:",
        "mov rax, r11", "shr rax, 60", "cmp eax, 8", "jne 4f",
        "mov r12d, r11d", "shl r12, 4", "add r12, [rip + {table}]",
        "mov r13, r11", "shr r13, 32", "and r13d, 0xfffffff",
        "cmp dword ptr [r12], 1", "jne 4f",
        "movzx eax, byte ptr [r12 + 4]", "cmp eax, r13d", "jne 4f",
        "movzx r14d, byte ptr [r12 + 5]",
        "cmp byte ptr [r12 + 6], 0", "jne 2f",
        "lea eax, [r14 - 1]", "cmp r13d, eax", "jge 4f",
        "mov rax, [r12 + 8]", "mov [rax + r13 * 8 + 8], r10",
        "1: inc byte ptr [r12 + 4]", "mov eax, 1", "shl rax, 32", "shl r11, 4", "shr r11, 4", "add rax, r11", "ret",
        // Text: 8 bytes in the row itself, or a block.
        "2: cmp r10, 256", "jae 4f", "lea rax, [r12 + 8]", "test r14d, r14d", "jne 3f",
        "cmp r13d, 8", "jge 4f", "mov [rax + r13], r10b", "jmp 1b",
        "3: lea r14d, [r14 * 8 - 8]", "cmp r13d, r14d", "jge 4f", "mov rax, [rax]", "mov [rax + r13 + 8], r10b", "jmp 1b",
        "4:",
        "push rbp", "mov rbp, rsp", "push rcx", "push rdx", "push rsi", "push rdi", "push r8", "push r9",
        "and rsp, -16", "mov rdi, r10", "mov rsi, r11", "call {cons}", "lea rsp, [rbp - 48]",
        "pop r9", "pop r8", "pop rdi", "pop rsi", "pop rdx", "pop rcx", "pop rbp", "ret",
        // The block of a tuple in rbx, with its count and length, that are in r10. r11 is where its page is. Only here rax
        // is lost.
        ".globl kx_tuple", "kx_tuple:",
        "mov r11, [r11]", "mov rbx, [r11]", "test rbx, rbx", "je 1f",
        "inc dword ptr [r11 + 8]", "mov rax, [rbx]", "mov [r11], rax", "mov [rbx], r10", "ret",
        "1: push rbp", "mov rbp, rsp", "push rcx", "push rdx", "push rsi", "push rdi", "push r8", "push r9",
        "and rsp, -16", "mov rdi, r10", "call {tuple}", "mov rbx, rax", "lea rsp, [rbp - 48]",
        "pop r9", "pop r8", "pop rdi", "pop rsi", "pop rdx", "pop rcx", "pop rbp", "ret",
        // Of the list in r11, the head in rax and r9 and the tail in r13 and rbx. With `last` the list goes away. With the
        // carry nothing was done: its row has to be freed, or something in it.
        ".macro KX_LIST last",
        "mov r12d, r11d", "shl r12, 4", "add r12, [rip + {table}]", "mov r13, r11", "shr r13, 32",
        ".if \\last", "cmp dword ptr [r12], 1", "je 20f", ".endif",
        "mov r14, [r12 + 8]", "cmp byte ptr [r12 + 6], 0", "jne 15f",
        "cmp byte ptr [r12 + 5], 0", "je 14f", "mov r9, [r14 + r13 * 8]",
        "10: cmp r13d, 1", "je 13f",
        "11: movabs rbx, -0x100000000", "add rbx, r11", ".if \\last", ".else", "inc dword ptr [r12]", ".endif", "mov r13d, 8",
        // The head, with one more owner.
        "12: mov r15, r9", "shr r15, 60", "jne 17f", "shl r9, 4", "sar r9, 4", "xor eax, eax", "ret",
        "17: cmp r15d, 2", "jne 18f", "mov rax, r9", "shl rax, 32", "or rax, 2", "xor r9d, r9d", "ret",
        "18: shl r9, 4", "shr r9, 4", "cmp r15d, 1", "je 19f", "mov eax, r15d", "cmp eax, 8", "jb 21f", "jne 22f",
        "mov r14d, r9d", "shl r14, 4", "add r14, [rip + {table}]", "inc dword ptr [r14]", "clc", "ret",
        "22: inc dword ptr [r9]", "21: clc", "ret",
        // A float, or an integer of more than 60 bits.
        "19: mov rax, [r9]", "mov r9, [r9 + 8]", "clc", "ret",
        // The last one of the piece. The tail is in the block.
        "13: mov rbx, [r14]", "mov r15, rbx", "shr r15, 60", "cmp r15d, 3", "je 16f", "cmp r15d, 8", "jne 9f",
        "shl rbx, 4", "shr rbx, 4", "mov r13d, ebx", "shl r13, 4", "add r13, [rip + {table}]", "inc dword ptr [r13]", "mov r13d, 8",
        ".if \\last", "dec dword ptr [r12]", ".endif", "jmp 12b",
        // With no block it has a single element, and no tail.
        "14: mov r9, r14",
        "16: xor ebx, ebx", "mov r13d, 3", ".if \\last", "dec dword ptr [r12]", ".endif", "jmp 12b",
        // Text: the bytes in the row itself, or in a block.
        "15: cmp byte ptr [r12 + 5], 0", "je 23f", "movzx r9d, byte ptr [r14 + r13 + 7]", "jmp 10b",
        "23: movzx r9d, byte ptr [r12 + r13 + 7]", "cmp r13d, 1", "je 16b", "jmp 11b",
        "9: stc", "ret",
        ".endm",
        ".globl kx_split", "kx_split:", "KX_LIST 0",
        ".globl kx_uncons", "kx_uncons:", "KX_LIST 1",
        // The only owner: the head leaves the piece.
        "20: cmp r13d, 1", "jbe 9b", "movzx r14d, byte ptr [r12 + 4]", "cmp r14d, r13d", "jne 9b", "mov r14, [r12 + 8]",
        "cmp byte ptr [r12 + 6], 0", "jne 25f", "mov r9, [r14 + r13 * 8]", "mov r15, r9", "shr r15, 60", "jne 26f",
        "shl r9, 4", "sar r9, 4", "xor eax, eax",
        "24: dec byte ptr [r12 + 4]", "movabs rbx, -0x100000000", "add rbx, r11", "mov r13d, 8", "clc", "ret",
        "25: xor eax, eax", "cmp byte ptr [r12 + 5], 0", "je 27f", "movzx r9d, byte ptr [r14 + r13 + 7]", "jmp 24b",
        "27: movzx r9d, byte ptr [r12 + r13 + 7]", "jmp 24b",
        "26: cmp r15d, 1", "je 9b", "cmp r15d, 2", "jne 28f", "mov rax, r9", "shl rax, 32", "or rax, 2", "xor r9d, r9d", "jmp 24b",
        "28: shl r9, 4", "shr r9, 4", "mov eax, r15d", "jmp 24b",
        ".globl kx_one", "kx_one:",
        "push rbp", "mov rbp, rsp", "and rsp, -16", "call {one}", "mov rsp, rbp", "pop rbp", "ret",
        ".globl kx_enter", "kx_enter:", "mov rax, [rsp + 8]", "push rbx", "push rbp", "push r12", "push r13", "push r14", "push r15",
        "call rax", "pop r15", "pop r14", "pop r13", "pop r12", "pop rbp", "pop rbx", "ret",
        table = sym list::TABLE, release = sym release, cons = sym cons, tuple = sym tuple, one = sym one,
    );
    unsafe extern "C" fn release(a: u64, b: u64) { Term::from_raw([a, b]).end() }
    unsafe extern "C" fn tuple(head: u64) -> *mut u64 {
        let l = Tuple::layout((head >> 32) as usize);
        let block = std::alloc::alloc(l) as *mut u64;
        if block.is_null() { std::alloc::handle_alloc_error(l); }
        block.write(head);
        block
    }
    unsafe extern "C" fn cons(h: u64, t: u64) -> u64 { list::cons_words(h, t).raw()[1] }

    /// Do an operation in the interpreter. Gives the code to go on with, whose last argument will be `at`.
    unsafe extern "C" fn one(vm: *mut Vm, ip: u64, budget: u64) -> Code {
        let vm = &mut *vm;
        let (piece, op) = ((ip >> 48) as usize, (ip << 16 >> 16) as *const Op);
        let idx = vm.jit.idx;
        vm.procs[idx].mod_id = vm.jit.pieces[piece].mod_id;
        let mut budget = budget as usize;
        let stop = vm.run::<ONE>(idx, &mut budget, op);
        let p = &mut vm.procs[idx];
        let y = p.y_stack.as_mut_ptr().add(p.cur_base);
        let j = &mut vm.jit;
        (j.budget, j.y) = (budget as u64, y);
        let mut to = j.ends.leave;
        match stop {
            Stop::At => {
                let (at, here) = (j.at, &j.pieces[piece]);
                let i = (at as usize).wrapping_sub(here.ops.as_ptr() as usize) / std::mem::size_of::<Op>();
                if i < here.at.len() { if here.at[i] != NONE { to = here.base + here.at[i] as usize; } }
                else if (*at).code == Do::Native { to = (*at).native(); }
            }
            stop => { j.at = std::ptr::null(); j.stop = Some(stop); }
        }
        std::mem::transmute::<usize, Code>(to)
    }

    /// Do an operation of a kind that has no piece. 0: go on; 1: its test failed; 2: leave it to `one`.
    unsafe extern "sysv64" fn help<const DO: u8>(vm: *mut Vm, op: *const Op, mod_id: usize) -> u32 {
        let vm = &mut *vm;
        vm.jit.mod_id = mod_id;
        match vm.run::<DO>(vm.jit.idx, &mut 2, op) { Stop::At if vm.jit.at == op.add(1) => 0, Stop::At => 1, _ => 2 }
    }
    type Help = unsafe extern "sysv64" fn(*mut Vm, *const Op, usize) -> u32;
    /// A short binary, with nothing of the interpreter.
    unsafe extern "sysv64" fn make_bin(vm: *mut Vm, op: *const Op, mod_id: usize) -> u32 {
        let (v, o) = (&mut *vm, &*op);
        let made = v.modules[mod_id].compact.as_ref().and_then(|c| v.short_bin(v.jit.idx, mod_id, &c.segments[o.b as usize]));
        let Some(bin) = made else { return help::<{ Do::MakeBin as u8 }>(vm, op, mod_id) };
        let (p, i) = (&mut v.procs[v.jit.idx], (o.c >> 4) as usize);
        *(if o.c & 3 == IN_X { &mut p.x[i] } else { &mut p.y_stack[p.cur_base + i] }) = Term::Bin(bin);
        0
    }
    fn helper(code: u8) -> Option<Help> {
        if code == Do::MakeBin as u8 { return Some(make_bin); }
        macro_rules! of { ($($d:ident)*) => { match code { $(x if x == Do::$d as u8 => Some(help::<{ Do::$d as u8 }> as Help),)* _ => None } }; }
        of!(Add Sub AddInt Swap IsBool IsBinary IsFun EqNum NeNum Eq Ne Lt Ge Gt Le Trim GetHead GetTail PutTuple SetElements MakeFun PutMap GetMap GetMaps Bif1 Bif2 This Seek Peek PeekNext Accept
            Mul And Or Xor BinStart BinInt BinPart BinSkip BinString BinEnd BinRest BinUtf8 BinPosition BinSeek BinNeed BinIs CallExt Send)
    }

    /// The piece for a BIF of one argument, and its number: the kinds of what it accepts, if it is a test.
    fn bif1(f: AtomId) -> (&'static str, i64) {
        use kind::*;
        match f {
            atom::NOT => ("not", 1), atom::TUPLE_SIZE => ("tuple_size", 1), atom::BYTE_SIZE => ("byte_size", 1), atom::MAP_SIZE => ("map_size", 1),
            _ => ("is_of", kinds(match f {
                atom::IS_ATOM => &[ATOM], atom::IS_INTEGER => &[INT, BIGINT], atom::IS_FLOAT => &[FLOAT], atom::IS_NUMBER => &[INT, BIGINT, FLOAT], atom::IS_LIST => &[NIL, CONS],
                atom::IS_TUPLE => &[TUPLE], atom::IS_MAP => &[MAP], atom::IS_PID => &[PID], atom::IS_FUNCTION => &[FUN], atom::IS_REFERENCE => &[REF, HANDLE], _ => &[],
            }) as i64),
        }
    }

    const NONE: u32 = u32::MAX;
    /// The kinds of operand that a piece was made for: a register, one with a value that needs no counting, one that is
    /// not needed any more, and a constant without and with counting.
    #[allow(dead_code)]
    mod loc { pub const X: u8 = 0; pub const Y: u8 = 1; pub const XP: u8 = 2; pub const YP: u8 = 3; pub const XL: u8 = 4; pub const YL: u8 = 5; pub const I: u8 = 6; pub const K: u8 = 7; }

    /// The numbers and addresses of an operation, and where it goes if its test fails.
    #[derive(Default, Clone, Copy)]
    struct Fill { n: [i64; 5], q: [u64; 6], fail: u32, other: Other }

    /// Who does an operation that is not the common case of its piece: `one`, the interpreter from here on, or a
    /// function of the VM for this kind of operation, if it was not the reason to be here. Or nobody: it was only tried.
    #[derive(Default, Clone, Copy, PartialEq, Eq, Hash)]
    enum Other { #[default] One, Leave, Help(u8, bool), Fail }

    /// A piece that is not copied each time, but called: its place in the table, and what the VM has for it.
    type Shared = (u16, u8, Other);

    struct Maker<'a> { t: &'a Tables, base: usize, buf: Vec<u8>, fails: Vec<(usize, u32)>, slow: Vec<(usize, u32, Other)>, op: u32, ends: Ends, shared: Vec<(usize, Shared)>, ops: u64,
        /// Return addresses, and the operations that they go to.
        backs: Vec<(usize, u32)>, region: usize }

    /// The small ones that all use: back to the interpreter for one operation or for good, and where a piece that was
    /// called goes when it ends, when its test fails, and for these two.
    #[derive(Default, Clone, Copy)]
    struct Ends { leave: usize, one: usize, out: usize, next: usize, fail: usize, back_one: usize, back_out: usize, retain: usize, release: usize }

    impl Maker<'_> {
        /// Copy a piece and fill its holes.
        fn put(&mut self, family: &str, index: usize, f: Fill) {
            let s = &self.t.stencils[self.t.families[family][index] as usize];
            let start = self.buf.len();
            self.buf.extend_from_slice(s.code);
            // The jump to what comes next is not needed at the end.
            let last = s.holes.last().is_some_and(|h| h.2 == Hole::Next && h.0 as usize + 4 == s.code.len() && s.code[h.0 as usize - 1] == 0xe9);
            if last { self.buf.truncate(self.buf.len() - 5); }
            let end = self.buf.len();
            for &(at, kind, hole, add) in &s.holes[..s.holes.len() - last as usize] {
                let at = start + at as usize;
                let value = match hole {
                    Hole::Number(i) => f.n[i as usize] + add as i64,
                    Hole::Wide(i) => f.q[i as usize] as i64,
                    Hole::Rows => list::table() as i64,
                    Hole::Next => end as i64 - at as i64 + add as i64,
                    Hole::Fail => { self.fails.push((at, f.fail)); continue; }
                    Hole::Slow => { self.slow.push((at, self.op, f.other)); continue; }
                    Hole::Address(a) => a as i64 + add as i64 - (self.base + at) as i64,
                };
                if kind == 1 { self.buf[at..at + 8].copy_from_slice(&value.to_le_bytes()); } else { self.buf[at..at + 4].copy_from_slice(&(value as i32).to_le_bytes()); }
            }
        }
        fn jump(&mut self, to: u32) { self.buf.push(0xe9); self.fails.push((self.buf.len(), to)); self.buf.extend([0; 4]); }
        /// Leave this operation to another.
        fn slow(&mut self, other: Other) { self.buf.push(0xe9); self.slow.push((self.buf.len(), self.op, other)); self.buf.extend([0; 4]); }
        /// The operation goes in r9, for who does not have it in its holes.
        fn this(&mut self, op: u32) { self.buf.extend([0x49, 0xb9]); self.buf.extend((self.ops + op as u64 * std::mem::size_of::<Op>() as u64).to_le_bytes()); }
        /// The code of the module goes in r12, for the calls that look at its links.
        fn links(&mut self, c: &Compact) { self.buf.extend([0x49, 0xbc]); self.buf.extend((c as *const Compact as u64).to_le_bytes()); }
        // The operations that take most of the code are written here in few bytes, with rax and r9 for a value, r10 and
        // r11 for what else is needed. The registers of a piece are x in rdi, y in rsi and the process in rdx.

        /// An instruction with a register, or a number that is part of it, and a place in memory.
        fn mem(&mut self, wide: bool, code: &[u8], reg: u8, base: u8, at: i64) {
            let rex = 0x40 | (wide as u8) << 3 | (reg >> 3) << 2 | base >> 3;
            if rex != 0x40 { self.buf.push(rex); }
            self.buf.extend(code);
            let short = i8::try_from(at).is_ok();
            self.buf.push(if at == 0 { 0 } else if short { 0x40 } else { 0x80 } | (reg & 7) << 3 | base & 7);
            if at != 0 { if short { self.buf.push(at as u8); } else { self.buf.extend((at as i32).to_le_bytes()); } }
        }
        fn load(&mut self, reg: u8, base: u8, at: i64) { self.mem(true, &[0x8b], reg, base, at); }
        fn save(&mut self, reg: u8, base: u8, at: i64) { self.mem(true, &[0x89], reg, base, at); }
        fn wide(&mut self, reg: u8, v: u64) {
            // Without the half that is zero, if it is.
            if v >> 32 == 0 { if reg > 7 { self.buf.push(0x41); } self.buf.push(0xb8 | reg & 7); self.buf.extend((v as u32).to_le_bytes()); }
            else { self.buf.extend([0x48 | reg >> 3, 0xb8 | reg & 7]); self.buf.extend(v.to_le_bytes()); }
        }
        /// Compare the kind of a term.
        fn kind(&mut self, base: u8, at: i64, kind: u8) { self.mem(false, &[0x80], 7, base, at); self.buf.push(kind); }
        /// Compare 4 or 8 bytes with a number.
        fn compare(&mut self, wide: bool, base: u8, at: i64, v: i32) {
            if let Ok(v) = i8::try_from(v) { self.mem(wide, &[0x83], 7, base, at); self.buf.push(v as u8); } else { self.mem(wide, &[0x81], 7, base, at); self.buf.extend(v.to_le_bytes()); }
        }
        /// Jump if the condition is true: to where the test of this operation fails, or to who does it instead.
        fn fails(&mut self, condition: u8, f: &Fill) { self.buf.extend([0x0f, 0x80 | condition]); self.fails.push((self.buf.len(), f.fail)); self.buf.extend([0; 4]); }
        fn leaves(&mut self, condition: u8, f: &Fill) { self.buf.extend([0x0f, 0x80 | condition]); self.slow.push((self.buf.len(), self.op, f.other)); self.buf.extend([0; 4]); }
        fn call(&mut self, to: usize) { self.buf.push(0xe8); let d = to as i64 - (self.base + self.buf.len()) as i64 - 4; self.buf.extend((d as i32).to_le_bytes()); }
        /// Count one more owner for the value in rax and r9, if it is of a kind that has them.
        fn retain(&mut self) { self.buf.extend([0x3c, kind::CONS, 0x72, 5]); self.call(self.ends.retain); }
        /// The value in rax and r9 goes to a register. If it may have something, that ends.
        fn result(&mut self, to: Operand, plain: bool) { let (base, at) = Self::place(to); self.replace(base, at, plain); }
        /// The same for a value that is anywhere.
        fn replace(&mut self, base: u8, at: i64, plain: bool) {
            if !plain { self.old(base, at); }
            self.save(0, base, at);
            self.save(9, base, at + 8);
        }
        /// What is there ends, if it may have something.
        fn old(&mut self, base: u8, at: i64) {
            self.kind(base, at, kind::CONS);
            self.buf.extend([0x72, if at == 0 { 8 } else if at < 128 { 9 } else { 12 }]);
            self.mem(true, &[0x8d], 11, base, at);
            self.call(self.ends.release);
        }
        fn place(o: Operand) -> (u8, i64) { (if o & 3 == IN_Y { 6 } else { 7 }, (o & !15) as i64) }

        /// Put in the process where the call that comes now returns to: mov r10, word; mov [rdx + cp], r10.
        fn back(&mut self, op: usize, mod_id: usize, pc: usize) {
            self.buf.extend([0x49, 0xba]);
            self.backs.push((self.buf.len(), op as u32));
            self.buf.extend(Return::to(mod_id, pc).unwrap().0.get().to_le_bytes());
            self.buf.extend([0x4c, 0x89, 0x92]);
            self.buf.extend((std::mem::offset_of!(Process, cp) as u32).to_le_bytes());
        }
        /// Go to other machine code that is there.
        fn go(&mut self, to: usize) { self.buf.push(0xe9); let d = to as i64 - (self.base + self.buf.len()) as i64 - 4; self.buf.extend((d as i32).to_le_bytes()); }
        /// The head and the tail of a list. With `Fail`, the carry tells that nothing was done.
        fn uncons(&mut self, o: &Op, head: bool, tail: bool, other: Other) {
            let y = |o: Operand| (o & 3 == IN_Y) as usize;
            let index = y(o.a()) * 4 + if o.a() & LAST != 0 { 8 } else { 0 } + y(o.b) * 2 + y(o.c);
            let (last, (base, at), mut out) = (o.a() & LAST != 0, Self::place(o.a()), vec![]);
            self.kind(base, at, kind::CONS);
            self.other(5, &mut out);
            self.load(11, base, at + 8);
            self.call(if last { kx_uncons } else { kx_split } as *const () as usize);
            self.other(2, &mut out);
            if last { self.mem(false, &[0xc6], 0, base, at); self.buf.push(kind::NIL); }
            self.result(o.b, head || last && o.b == o.a() & !LAST);
            let (base, at) = Self::place(o.c);
            if !tail && !(last && o.c == o.a() & !LAST) { self.old(base, at); }
            self.save(13, base, at);
            self.save(3, base, at + 8);
            if other == Other::Fail { self.buf.push(0xf8); }
            self.buf.push(0xe9);
            let done = self.buf.len();
            self.buf.extend([0; 4]);
            let here = self.buf.len();
            for from in out { self.patch(from, here); }
            self.share("get_list", index, 0, other, true);
            let here = self.buf.len();
            self.patch(done, here);
        }
        /// A jump whose place is still to be known.
        fn other(&mut self, condition: u8, out: &mut Vec<usize>) { self.buf.extend([0x0f, 0x80 | condition]); out.push(self.buf.len()); self.buf.extend([0; 4]); }
        /// Call a shared piece, or jump to it if nothing comes back.
        fn share(&mut self, family: &str, index: usize, with: u8, other: Other, back: bool) {
            self.this(self.op);
            self.buf.push(if back { 0xe8 } else { 0xe9 });
            self.shared.push((self.buf.len(), (self.t.families[family][index], with, other)));
            self.buf.extend([0; 4]);
        }
        /// The function of the VM for an operation, and maybe a jump if its test fails.
        fn help(&mut self, index: usize, code: Do, other: Other, fail: u32) {
            self.share("help", index, code as u8, other, true);
            if fail != NONE { self.buf.extend([0x0f, 0x82]); self.fails.push((self.buf.len(), fail)); self.buf.extend([0; 4]); }
        }
        /// Copy a shared piece. Only those that jump away have no way back.
        fn put_shared(&mut self, (id, with, other): Shared, back: bool) -> usize {
            let (s, start, e) = (&self.t.stencils[id as usize], self.buf.len(), self.ends);
            self.buf.extend_from_slice(s.code);
            for &(at, kind, hole, add) in &s.holes {
                let at = start + at as usize;
                let far = |to: usize| to as i64 + add as i64 - (self.base + at) as i64;
                let value = match hole {
                    Hole::Wide(_) => helper(with).unwrap() as usize as i64,
                    Hole::Rows => list::table() as i64,
                    Hole::Next => far(e.next),
                    Hole::Fail => far(e.fail),
                    Hole::Slow => far(match (other, back) { (Other::Fail, _) => e.fail, (Other::Leave, true) => e.back_out, (_, true) => e.back_one, (Other::Leave, _) => e.out, _ => e.one }),
                    Hole::Address(a) => far(a),
                    Hole::Number(_) => unreachable!(),
                };
                if kind == 1 { self.buf[at..at + 8].copy_from_slice(&value.to_le_bytes()); } else { self.buf[at..at + 4].copy_from_slice(&(value as i32).to_le_bytes()); }
            }
            self.base + start
        }
        fn patch(&mut self, at: usize, to: usize) { let d = to as i64 - at as i64 - 4; self.buf[at..at + 4].copy_from_slice(&(d as i32).to_le_bytes()); }
    }

    /// From the start of a function to where it takes a frame of this size: the tests of X registers with their results, an
    /// element taken from a list, and what comes after the frame.
    fn way(ops: &[Op], first: usize, size: u32) -> Option<(Vec<(usize, bool)>, Option<usize>, usize)> {
        let (mut left, mut tries) = (vec![(first, vec![], None)], 0);
        while let Some((i, path, taken)) = left.pop() {
            tries += 1;
            if tries > 24 || path.len() > 4 { continue; }
            let o = ops.get(i)?;
            let x = o.a() & 3 == IN_X;
            let there = (i as i64 + o.jump() as i32 as i64) as usize;
            match o.code {
                Do::Allocate if o.a() == size => return Some((path, taken, i + 1)),
                Do::Jump if o.jump() != RAISES => left.push((there, path, taken)),
                Do::GetList if x && taken.is_none() && o.b & 3 == IN_X && o.c & 3 == IN_X => left.push((i + 1, path, Some(i))),
                Do::IsType | Do::IsList | Do::EqAtom | Do::NeAtom | Do::EqInt | Do::NeInt if x && taken.is_none() && o.jump() != RAISES
                    && (!matches!(o.code, Do::IsType | Do::IsList) || o.b.is_power_of_two()) => {
                    let with = |is| { let mut p = path.clone(); p.push((i, is)); p };
                    left.push((there, with(false), taken));
                    left.push((i + 1, with(true), taken));
                }
                _ => {}
            }
        }
        None
    }

    impl Tables {
        /// None if this processor or this build has no machine code.
        fn read(vm_symbols: &[(&str, usize)]) -> Option<Tables> {
            struct Reader(&'static [u8]);
            impl Reader {
                fn bytes(&mut self, n: usize) -> &'static [u8] { let (a, b) = self.0.split_at(n); self.0 = b; a }
                fn byte(&mut self) -> u8 { self.bytes(1)[0] }
                fn short(&mut self) -> u16 { u16::from_le_bytes(self.bytes(2).try_into().unwrap()) }
                fn name(&mut self) -> &'static str { let n = self.byte() as usize; std::str::from_utf8(self.bytes(n)).unwrap() }
            }
            if BLOB.is_empty() { return None; }
            let mut r = Reader(BLOB);
            let mut holes = vec![];
            for _ in 0..r.short() {
                let name = r.name();
                holes.push(match name {
                    "kx_next" => Hole::Next, "kx_fail" => Hole::Fail, "kx_slow" => Hole::Slow, "KX_ROWS" => Hole::Rows,
                    _ => match (name.strip_prefix("KX_N"), name.strip_prefix("KX_Q")) {
                        (Some(i), _) => Hole::Number(i.parse().ok()?),
                        (_, Some(i)) => Hole::Wide(i.parse().ok()?),
                        _ => Hole::Address(vm_symbols.iter().find(|s| s.0 == name)?.1),
                    },
                });
            }
            let mut families = HashMap::new();
            for _ in 0..r.short() { let name = r.name(); families.insert(name, (0..r.short()).map(|_| r.short()).collect()); }
            let mut stencils = vec![];
            for _ in 0..r.short() {
                let (len, n) = (r.short() as usize, r.short());
                let list = (0..n).map(|_| { let (at, kind, to) = (r.short(), r.byte(), r.byte()); (at, kind, holes[to as usize], i32::from_le_bytes(r.bytes(4).try_into().unwrap())) }).collect();
                stencils.push(Stencil { code: r.bytes(len), holes: list });
            }
            Some(Tables { families, stencils })
        }
    }

    impl Jit {
        /// The calls until the next look: from 1000 to 3000.
        pub fn next(&mut self) -> usize {
            self.vary = self.vary.wrapping_mul(1664525).wrapping_add(1013904223);
            1000 + (self.vary >> 16) as usize % 2000
        }

        /// Turned off by KYLIX_JIT=0, and where the system does not let a program write its own code.
        pub fn start(&mut self) {
            let set = env::var_os("KYLIX_JIT");
            self.log = set.as_ref().is_some_and(|v| v == "log");
            self.eager = set.as_ref().is_some_and(|v| v == "all");
            // Without pools there is no limit.
            let limit = match memory::limit() { 0 => usize::MAX, n => n };
            self.after = if self.eager { 1 } else { ((128 << 20) / limit).clamp(2, 16) as u8 };
            if set.is_some_and(|v| v == "0") || !counts_first() { return; }
            let symbols = [("kx_one", kx_one as *const () as usize), ("kx_release", kx_release as *const () as usize), ("kx_cons", kx_cons as *const () as usize)];
            let Some(t) = Tables::read(&symbols) else { return };
            // `Return` has 22 bits for a place in it.
            let size = if self.eager { 4 << 20 } else { limit / 16 }.clamp(256 << 10, 4 << 20) & !4095;
            // SAFETY: new memory, near the program for its calls to have 32 bits.
            unsafe {
                let near = one as *const () as usize;
                let region = (1..60).map(|i| mmap((near + (i << 24) & !4095) as *mut u8, size, 3, 0x100022, -1, 0) as usize).find(|a| *a != usize::MAX);
                let Some(region) = region else { return };
                if region.abs_diff(near) > 1 << 30 { return; }
                (self.region, self.size) = (region, size);
            }
            let mut m = Maker { t: &t, base: self.region, buf: vec![], fails: vec![], slow: vec![], op: 0, ends: Ends::default(), shared: vec![], ops: 0, backs: vec![], region: self.region };
            let mut e = Ends::default();
            for (name, to) in [("leave", &mut e.leave), ("one", &mut e.one), ("out", &mut e.out)] { *to = m.base + m.buf.len(); m.put(name, 0, Fill::default()); }
            // clc; ret, stc; ret and two of add rsp, 8; jmp.
            (e.next, e.fail) = (m.base + m.buf.len(), m.base + m.buf.len() + 2);
            m.buf.extend([0xf8, 0xc3, 0xf9, 0xc3]);
            for (to, from) in [(&mut e.back_one, e.one), (&mut e.back_out, e.out)] {
                *to = m.base + m.buf.len();
                m.buf.extend([0x48, 0x83, 0xc4, 8, 0xe9]);
                m.buf.extend(((from as i64 - (m.base + m.buf.len()) as i64 - 4) as i32).to_le_bytes());
            }
            // cmp al, CONS; jne; mov r10d, r9d; shl r10, 4; mov r11, TABLE; inc dword [r10 + r11]; ret; inc dword [r9]; ret.
            e.retain = m.base + m.buf.len();
            m.buf.extend([0x3c, kind::CONS, 0x75, 22, 0x45, 0x89, 0xca, 0x49, 0xc1, 0xe2, 4, 0x49, 0xbb]);
            m.buf.extend((list::table() as u64).to_le_bytes());
            m.buf.extend([0x43, 0xff, 0x04, 0x1a, 0xc3, 0x41, 0xff, 0x01, 0xc3]);
            // The value at r11: mov r10, [r11]; mov r11, [r11 + 8]; jmp kx_release.
            e.release = m.base + m.buf.len();
            m.buf.extend([0x4d, 0x8b, 0x13, 0x4d, 0x8b, 0x5b, 8]);
            m.go(kx_release as *const () as usize);
            self.ends = e;
            let code = m.buf;
            if !self.write(&code) { return; }
            self.first = self.used;
            self.tables = Some(t);
        }

        fn write(&mut self, code: &[u8]) -> bool {
            // SAFETY: the region is ours, and nothing in it runs now.
            unsafe {
                if self.used + code.len() > self.size { return false; }
                let to = self.region + self.used;
                let (page, len) = (to & !4095, (to + code.len() + 4095 & !4095) - (to & !4095));
                if mprotect(page as *mut u8, len, 3) != 0 { return false; }
                std::ptr::copy_nonoverlapping(code.as_ptr(), to as *mut u8, code.len());
                if mprotect(page as *mut u8, len, 5) != 0 { return false; }
            }
            self.used = self.used + code.len() + 15 & !15;
            true
        }

    }

    /// Whether what is counted starts with its count, as the pieces suppose.
    fn counts_first() -> bool {
        let count = |t: &Term| unsafe { *(Term::load(t)[1] as *const u32) };
        [Term::tuple(vec![Term::Nil]), Term::BigInt(Rc::new(BigInt::zero())), Term::Bin(BinVal::copy_of(b"x")), Term::Fun(Rc::new(FunVal::Export { module: 0, func: 0, arity: 0 }))]
            .iter().all(|t| count(t) == 1 && { let u = t.clone(); let two = count(t) == 2; drop(u); two && count(t) == 1 })
    }

    impl Op {
        /// The machine code of a `Do::Native`.
        #[inline(always)]
        pub fn native(&self) -> usize { self.known() as usize }
    }

    impl Vm {
        /// A look at what runs: the start of this function. One that is seen again gets machine code.
        #[cold]
        pub fn sample(&mut self, mod_id: usize, pc: usize) {
            if !std::mem::replace(&mut self.jit.tried, true) { self.jit.start(); }
            if self.jit.tables.is_none() { return; }
            let m = &self.modules[mod_id];
            let i = m.code.partition_point(|p| p.start as usize <= pc) - 1;
            let n = self.jit.seen.entry((mod_id, i as u32)).or_insert(0);
            *n = n.saturating_add(1);
            if *n != self.jit.after { return; }
            let (made, used) = (self.make(mod_id, i).is_some(), self.jit.used);
            if self.jit.log {
                let m = &self.modules[mod_id];
                let f = &m.functions[m.code[i].function as usize];
                eprintln!("jit: {}:{}/{} {}", self.atoms.get(m.name), self.atoms.get(f.name), f.arity, if made { format!("{} bytes in all", used) } else { "no".into() });
            }
        }

        /// Back to the start: the operations of all are again those of the interpreter.
        fn drop_machine_code(&mut self) {
            self.leave_machine_code();
            for piece in std::mem::take(&mut self.jit.pieces) {
                let Some(c) = self.modules[piece.mod_id].compact.as_deref_mut() else { continue };
                let Some(i) = c.places.iter().position(|p| p.0 == piece.ops.as_ptr()) else { continue };
                let own = c.places.remove(i).1 as usize;
                for (i, o) in piece.ops.iter().enumerate() {
                    // SAFETY: as when it was changed. Nothing in machine code runs now.
                    unsafe {
                        let to = c.pieces[own].as_ptr().add(i) as *mut Op;
                        if (*to).code == Do::Native { std::ptr::write_volatile(to, *o); }
                    }
                }
            }
            self.jit.shared.clear();
            self.jit.seen.clear();
            (self.jit.used, self.jit.refused) = (self.jit.first, 0);
        }

        /// Make the machine code of a function.
        fn make(&mut self, mod_id: usize, piece: usize) -> Option<()> {
            if self.jit.pieces.len() >= 1 << 15 { return None; }
            // What is a BIF is called in another way.
            let version = self.code_version;
            let c = self.modules[mod_id].compact.as_deref()?;
            let calls: Vec<_> = c.pieces.get(piece)?.iter().filter(|o| o.code == Do::CallExt && c.links[o.c as usize].get().version != version).map(|o| (o.a as usize, o.c as usize)).collect();
            for (import, link) in calls {
                let (native, bif) = self.find_bif(self.modules[mod_id].imports[import]);
                if native || bif.is_some() { self.modules[mod_id].compact.as_deref()?.links[link].set(Link { version, module: 0, label: 0, op: std::ptr::null(), bif }); }
            }
            let c = self.modules[mod_id].compact.as_deref_mut()?;
            let ops: Box<[Op]> = c.pieces.get(piece)?.clone();
            let n = ops.len();
            if n > 4000 || ops.iter().any(|o| o.code == Do::Native) { return None; }
            let j = &self.jit;
            let t = j.tables.as_ref()?;
            let index = |i: usize, d: u32| (i as i64 + d as i32 as i64) as usize;

            // Where something comes from another place: nothing is known of the registers there. And where the
            // interpreter enters: the start and the returns.
            let (mut target, mut entry, mut reached) = (vec![false; n], vec![false; n], vec![false; n]);
            for (i, o) in ops.iter().enumerate() {
                if o.jump() != RAISES { target[index(i, o.jump())] = true; }
                if let Do::Select | Do::SelectArity = o.code { for to in &c.selects[o.b as usize].to { if *to != RAISES { target[index(i, *to)] = true; } } }
                if matches!(o.code, Do::Call | Do::CallExt | Do::CallFun) && (o.code == Do::Call || o.flag == 0) && i + 1 < n { entry[i + 1] = true; }
            }
            let first = (0..n).find(|i| ops[*i].code != Do::Slow)?;
            entry[first] = true;
            // The frame at each operation, that is the same whatever way leads there.
            let mut sizes: Vec<Option<u32>> = vec![None; n];
            let (mut seen, mut left) = (vec![false; n], vec![(first, None)]);
            while let Some((i, size)) = left.pop() {
                if i >= n || seen[i] { continue; }
                (seen[i], sizes[i]) = (true, size);
                let o = ops[i];
                let after = match o.code { Do::Allocate => Some(o.a()), Do::Deallocate | Do::Trim => None, _ => size };
                if o.jump() != RAISES { left.push((index(i, o.jump()), size)); }
                if let Do::Select | Do::SelectArity = o.code { left.extend(c.selects[o.b as usize].to.iter().filter(|to| **to != RAISES).map(|to| (index(i, *to), size))); }
                if !matches!(o.code, Do::Return | Do::Leave | Do::CallOnly | Do::CallLast | Do::Jump | Do::PutLists) { left.push((i + 1, after)); }
            }
            let number = (j.pieces.len() as u64) << 48;
            let mut m = Maker { t, base: j.region + j.used, buf: vec![], fails: vec![], slow: vec![], op: 0, ends: j.ends, shared: vec![], ops: ops.as_ptr() as u64 | number, backs: vec![], region: j.region };
            let (mut at, mut kept): (Vec<u32>, Vec<Term>) = (vec![NONE; n], vec![]);
            // The registers known to have what needs no counting.
            let mut plain = Live::default();
            // How many Y registers the frame has, if it is known.
            let mut frame = None;
            // Those known to have a tuple, and its length.
            let mut tuples: Vec<(Operand, u32)> = vec![];
            let mut i = 0;
            while i < n {
                let o = ops[i];
                if !(entry[i] || target[i] || i > 0 && reached[i - 1]) { i += 1; continue; }
                // Who comes back from a call finds the Y registers as they were.
                let returns = i > 0 && i != first && at[i - 1] != NONE && matches!(ops[i - 1].code, Do::Call | Do::CallExt | Do::CallFun);
                if target[i] || entry[i] && !returns { (plain, frame) = (Live::default(), sizes[i]); }
                if target[i] || entry[i] { tuples.clear(); }
                // Whether a frame that goes away has nothing to release.
                let empty = |plain: &Live| frame.is_some_and(|n| n < 127 && !plain.y & ((1u128 << n) - 1) == 0) as usize;
                if !matches!(o.code, Do::Element | Do::Elements | Do::Arity | Do::Tagged | Do::IsType | Do::EqAtom | Do::NeAtom | Do::EqInt | Do::NeInt) { tuples.clear(); }
                at[i] = m.buf.len() as u32;
                m.op = i as u32;
                // Whether the next one follows, and what an operand is.
                let mut follows = true;
                let bit = |o: Operand| match o & 3 { IN_X => Live::bit(o as usize >> 4), IN_Y => Some(o as usize >> 4).filter(|y| *y < 127), _ => None };
                let is_plain = |plain: &Live, o: Operand| bit(o).is_some_and(|b| if o & 3 == IN_X { plain.x } else { plain.y } >> b & 1 != 0);
                let set = |plain: &mut Live, o: Operand, is: bool| if let Some(bit) = bit(o) {
                    let bit = 1u128 << bit;
                    let r = if o & 3 == IN_X { &mut plain.x } else { &mut plain.y };
                    if is { *r |= bit } else { *r &= !bit }
                };
                let y = |o: Operand| (o & 3 == IN_Y) as usize;
                let off = |o: Operand| (o & !15) as i64;
                let to = |plain: &Live, o: Operand| y(o) + if is_plain(plain, o) { 2 } else { 0 };
                let mut f = Fill { other: if helper(o.code as u8).is_some() { Other::Help(o.code as u8, o.jump() != RAISES) } else { Other::One }, fail: if o.jump() != RAISES { index(i, o.jump()) as u32 } else { NONE }, ..Fill::default() };
                let constant = |o: Operand| &c.constants[(o >> 4) as usize];
                let register = |o: Operand| o & 3 != IN_K;
                let int = |o: Operand| match (o & 3 == IN_K).then(|| constant(o)) { Some(Term::Int(v)) => Some(*v), _ => None };
                // A test with no place to go raises an error, in the interpreter.
                // Put the value of an operand in rax and r9, for who will keep it. Whether it needs no counting.
                let value = |m: &mut Maker, kept: &mut Vec<Term>, plain: &Live, from: Operand| {
                    let known = if from & 3 == IN_K { constant(from).is_plain() } else { is_plain(plain, from) };
                    if from & 3 == IN_K {
                        if !known { kept.push(constant(from).clone()); }
                        // SAFETY: what is counted has an owner of its own.
                        let v = unsafe { Term::load(constant(from)) };
                        if v[0] as u8 == kind::ATOM { m.wide(0, kind::ATOM as u64 | v[0] >> 32 << 32); } else if constant(from).is_plain() { m.wide(0, v[0]); } else { m.wide(0, v[0] as u8 as u64); }
                        m.wide(9, if matches!(v[0] as u8, kind::ATOM | kind::NIL) { 0 } else { v[1] });
                        if !known { m.call(m.ends.retain); }
                    } else {
                        let (base, at) = Maker::place(from);
                        m.load(0, base, at);
                        m.load(9, base, at + 8);
                        // The last use: nothing is left there.
                        if known {} else if from & LAST != 0 { m.mem(false, &[0xc6], 0, base, at); m.buf.push(kind::NIL); } else { m.retain(); }
                    }
                    known
                };
                let branches = o.jump() != RAISES;
                // The bits that an operation of a binary takes, if it is known.
                let size = if matches!(o.code, Do::BinInt | Do::BinSkip) { int(o.b).and_then(|n| n.checked_mul(o.n as i64)).filter(|n| *n < 1 << 30) } else { None };
                match o.code {
                    Do::Slow | Do::Native => { m.slow(Other::Leave); follows = false; }
                    Do::Move | Do::Moves | Do::MovesCall | Do::MovesCallOnly | Do::MovesCallLast | Do::MovesReturn | Do::MovesLeave => {
                        let known = value(&mut m, &mut kept, &plain, o.b);
                        m.result(o.c, is_plain(&plain, o.c));
                        if o.b & 3 != IN_K && o.b & LAST != 0 { set(&mut plain, o.b, true); }
                        set(&mut plain, o.c, known);
                    }
                    Do::IsType | Do::IsList if branches && register(o.a()) => {
                        let (base, at) = Maker::place(o.a());
                        if o.b.is_power_of_two() { m.kind(base, at, o.b.trailing_zeros() as u8); m.fails(5, &f); } else {
                            (f.n[0], f.n[1]) = (off(o.a()), o.b as i64);
                            m.put("kind", y(o.a()), f);
                        }
                        // Those kinds are the plain ones.
                        if o.b >> kind::CONS == 0 { set(&mut plain, o.a(), true); }
                    }
                    Do::EqAtom | Do::NeAtom if branches && register(o.a()) => {
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::ATOM);
                        if o.code == Do::EqAtom { m.fails(5, &f); }
                        let skip = m.buf.len();
                        if o.code == Do::NeAtom { m.buf.extend([0x75, 0]); }
                        m.compare(false, base, at + 4, o.b as i32);
                        m.fails(if o.code == Do::EqAtom { 5 } else { 4 }, &f);
                        if o.code == Do::NeAtom { m.buf[skip + 1] = (m.buf.len() - skip - 2) as u8; }
                        if o.code == Do::EqAtom { set(&mut plain, o.a(), true); }
                    }
                    Do::EqInt | Do::NeInt if branches && register(o.a()) => {
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::INT);
                        if o.code == Do::EqInt { m.fails(5, &f); }
                        let skip = m.buf.len();
                        if o.code == Do::NeInt { m.buf.extend([0x75, 0]); }
                        m.compare(true, base, at + 8, o.b as i32);
                        m.fails(if o.code == Do::EqInt { 5 } else { 4 }, &f);
                        if o.code == Do::NeInt { m.buf[skip + 1] = (m.buf.len() - skip - 2) as u8; }
                        if o.code == Do::EqInt { set(&mut plain, o.a(), true); }
                    }
                    Do::Lt | Do::Ge | Do::Eq | Do::Ne if branches && register(o.a()) && (register(o.b) || int(o.b).is_some()) => {
                        f.n[0] = off(o.a());
                        let b = if let Some(v) = int(o.b) { f.q[3] = v as u64; 2 } else { f.n[1] = off(o.b); y(o.b) };
                        m.put(match o.code { Do::Lt => "lt", Do::Ge => "ge", Do::Eq => "eq", _ => "ne" }, y(o.a()) * 3 + b, f);
                    }
                    Do::Gt | Do::Le if branches && register(o.a()) && int(o.b).is_some() => {
                        (f.n[0], f.q[3]) = (off(o.a()), int(o.b).unwrap() as u64);
                        m.put(if o.code == Do::Gt { "gt_than" } else { "le_than" }, y(o.a()), f);
                    }
                    Do::Jump if branches => { m.jump(f.fail); follows = false; }
                    Do::Arity if branches && register(o.a()) => {
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::TUPLE);
                        m.fails(5, &f);
                        m.load(11, base, at + 8);
                        m.compare(false, 11, 4, o.b as i32);
                        m.fails(5, &f);
                        tuples.push((o.a() & !LAST, o.b));
                        // This one did the work of the next, too.
                        if o.flag == 1 && i + 2 < n && !target[i + 1] { reached[i] = true; reached[i + 1] = true; i += 2; continue; }
                    }
                    Do::Tagged if branches && register(o.a()) => {
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::TUPLE);
                        m.fails(5, &f);
                        m.load(11, base, at + 8);
                        m.compare(false, 11, 4, o.b as i32);
                        m.fails(5, &f);
                        m.kind(11, 8, kind::ATOM);
                        m.fails(5, &f);
                        m.compare(false, 11, 12, o.c as i32);
                        m.fails(5, &f);
                        tuples.push((o.a() & !LAST, o.b));
                    }
                    Do::Element | Do::Elements if register(o.a()) => {
                        (f.n[0], f.n[1], f.n[2], f.n[3]) = (off(o.a()), o.b as i64 * 16 + 8, off(o.c), o.b as i64);
                        let a = y(o.a()) + if o.a() & LAST != 0 { 2 } else { 0 };
                        if a < 2 && o.flag == 0 {
                            let (base, at) = Maker::place(o.a());
                            let known = tuples.iter().any(|t| t.0 == o.a() && t.1 > o.b);
                            if !known { m.kind(base, at, kind::TUPLE); m.leaves(5, &f); }
                            m.load(11, base, at + 8);
                            if !known { m.compare(false, 11, 4, o.b as i32); m.leaves(6, &f); }
                            m.load(0, 11, o.b as i64 * 16 + 8);
                            m.load(9, 11, o.b as i64 * 16 + 16);
                            m.retain();
                            m.result(o.c, is_plain(&plain, o.c));
                        } else if a < 2 { m.put("take_element", a * 4 + to(&plain, o.c), f); }
                        else { m.share("last_element", (a - 2) * 4 + to(&plain, o.c), 0, Other::One, true); }
                        if o.a() & LAST != 0 { set(&mut plain, o.a(), true); }
                        set(&mut plain, o.c, false);
                        tuples.retain(|t| t.0 != o.c & !LAST && t.0 | LAST != o.a());
                    }
                    Do::GetList if register(o.a()) => {
                        m.uncons(&o, is_plain(&plain, o.b), is_plain(&plain, o.c), Other::One);
                        if o.a() & LAST != 0 { set(&mut plain, o.a(), true); }
                        set(&mut plain, o.b, false);
                        set(&mut plain, o.c, false);
                    }
                    Do::GetHead | Do::GetTail if register(o.a()) => {
                        let a = y(o.a()) + if o.a() & LAST != 0 { 2 } else { 0 };
                        m.share(if o.code == Do::GetHead { "get_head" } else { "get_tail" }, a * 2 + y(o.c), 0, Other::One, true);
                        if o.a() & LAST != 0 { set(&mut plain, o.a(), true); }
                        set(&mut plain, o.c, false);
                    }
                    Do::Swap => {
                        (f.n[0], f.n[2]) = (off(o.a()), off(o.c));
                        m.put("swap", y(o.a()) * 2 + y(o.c), f);
                        let (a, c) = (is_plain(&plain, o.a()), is_plain(&plain, o.c));
                        set(&mut plain, o.a(), c);
                        set(&mut plain, o.c, a);
                    }
                    Do::IsBinary | Do::IsBool if branches && register(o.a()) => {
                        f.n[0] = off(o.a());
                        m.put(if o.code == Do::IsBool { "is_bool" } else { "is_binary" }, y(o.a()), f);
                        if o.code == Do::IsBool { set(&mut plain, o.a(), true); }
                    }
                    Do::IsFun if branches && register(o.a()) => {
                        (f.n[0], f.n[1]) = (off(o.a()), o.b as i64);
                        m.put("is_fun", y(o.a()), f);
                    }
                    Do::Bif1 if register(o.a()) && matches!(o.n as AtomId, atom::HD | atom::TL) => {
                        m.share(if o.n as AtomId == atom::HD { "get_head" } else { "get_tail" }, y(o.a()) * 2 + y(o.c), 0, Other::One, true);
                        set(&mut plain, o.c, false);
                    }
                    Do::Bif1 if register(o.a()) && { f.n[1] = bif1(o.n as AtomId).1; f.n[1] != 0 } => {
                        (f.n[0], f.n[2]) = (off(o.a()), off(o.c));
                        m.put(bif1(o.n as AtomId).0, y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::Bif2 if o.n as AtomId == atom::ELEMENT && register(o.b) && (register(o.a()) || int(o.a()).is_some_and(|n| (1..1 << 24).contains(&n))) => {
                        (f.n[0], f.n[2]) = (off(o.b), off(o.c));
                        if let Some(n) = int(o.a()) {
                            (f.n[1], f.n[3]) = (n * 16 - 8, n - 1);
                            m.put("element", y(o.b) * 4 + to(&plain, o.c), f);
                        } else {
                            f.n[1] = off(o.a());
                            m.put("element_at", (y(o.a()) * 2 + y(o.b)) * 4 + to(&plain, o.c), f);
                        }
                        set(&mut plain, o.c, false);
                    }
                    Do::Bif2 if o.n as AtomId == atom::ELEMENT && register(o.a()) && o.b & 3 == IN_K && matches!(constant(o.b), Term::Tuple(_)) => {
                        // SAFETY: the module keeps its constants for as long as its code.
                        (f.n[1], f.n[2], f.q[3]) = (off(o.a()), off(o.c), unsafe { Term::load(constant(o.b))[1] });
                        m.put("element_in", y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, false);
                    }
                    Do::Bif2 if o.n as AtomId == atom::IS_MAP_KEY && register(o.b) && (o.a() & 3 == IN_K && matches!(constant(o.a()), Term::Atom(_))) => {
                        let Term::Atom(k) = constant(o.a()) else { unreachable!() };
                        (f.n[0], f.n[2], f.q[3]) = (off(o.b), off(o.c), *k as u64);
                        m.put("has_key", y(o.b) * 2 + y(o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::GetMap if o.flag == 0 && branches && register(o.a()) && (o.b & 3 == IN_K && matches!(constant(o.b), Term::Atom(_))) => {
                        let Term::Atom(k) = constant(o.b) else { unreachable!() };
                        (f.n[0], f.n[2], f.q[3]) = (off(o.a()), off(o.c), *k as u64);
                        m.put("get_key", y(o.a()) * 2 + y(o.c), f);
                        set(&mut plain, o.c, false);
                    }
                    Do::GetMap if o.flag == 0 && branches && register(o.a()) && register(o.b) => {
                        (f.n[0], f.n[1], f.n[2]) = (off(o.a()), off(o.b), off(o.c));
                        m.put("get_key_in", y(o.a()) * 4 + y(o.b) * 2 + y(o.c), f);
                        set(&mut plain, o.c, false);
                    }
                    // A comparison whose result is kept.
                    Do::Bif2 if { let (a, b) = if register(o.a()) { (o.a(), o.b) } else { (o.b, o.a()) };
                        matches!(o.n as AtomId, atom::EQ_EXACT..=atom::GE) && register(a)
                            && (register(b) || int(b).is_some() || o.n as AtomId <= atom::NE_EXACT && matches!(constant(b), Term::Atom(_))) } => {
                        // The register first: n < X is X > n.
                        let (mut how, a, b) = (o.n as usize - atom::EQ_EXACT as usize, o.a(), o.b);
                        let (a, b) = if register(a) { (a, b) } else { if how > 1 { how ^= 6; } (b, a) };
                        (f.n[0], f.n[2]) = (off(a), off(o.c));
                        let kind = if register(b) { f.n[1] = off(b); y(b) } else if let Some(v) = int(b) { f.q[3] = v as u64; 2 } else {
                            let Term::Atom(v) = constant(b) else { unreachable!() };
                            f.q[3] = *v as u64;
                            3
                        };
                        m.put("truth", ((how * 2 + y(a)) * 4 + kind) * 2 + y(o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::PutList => {
                        let kind = |o: Operand| if o & 3 == IN_K { 6 } else { y(o) + if is_plain(&plain, o) { 2 } else if o & LAST != 0 { 4 } else { 0 } };
                        m.share("put_list", (kind(o.a()) * 7 + kind(o.b)) * 2 + y(o.c), 0, Other::One, true);
                        for r in [o.a(), o.b] { if register(r) && r & LAST != 0 { set(&mut plain, r, true); } }
                        set(&mut plain, o.c, false);
                    }
                    Do::Add | Do::Sub | Do::Mul | Do::And | Do::Or | Do::Xor if register(o.a()) && (register(o.b) || matches!(constant(o.b), Term::Int(_) | Term::Float(_))) => {
                        (f.n[0], f.n[2]) = (off(o.a()), off(o.c));
                        let b = if register(o.b) { f.n[1] = off(o.b); y(o.b) } else {
                            match constant(o.b) { Term::Float(v) => { f.q[3] = v.to_bits(); 3 } _ => { f.q[3] = int(o.b).unwrap() as u64; 2 } }
                        };
                        let name = match o.code { Do::Add => "add", Do::Sub => "sub", Do::Mul => "mul", Do::And => "and", Do::Or => "or", _ => "xor" };
                        m.put(name, (y(o.a()) * 4 + b) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    // Of integers. The interpreter does it for the others.
                    Do::AddInt if register(o.a()) && !branches => {
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::INT);
                        m.leaves(5, &f);
                        m.load(0, base, at + 8);
                        let n = o.b as i32;
                        if let Ok(n) = i8::try_from(n) { m.buf.extend([0x48, 0x83, 0xc0, n as u8]); } else { m.buf.extend([0x48, 0x05]); m.buf.extend(n.to_le_bytes()); }
                        m.leaves(0, &f);
                        let (base, at) = Maker::place(o.c);
                        if o.a() & !LAST != o.c {
                            if !is_plain(&plain, o.c) { m.old(base, at); }
                            m.mem(true, &[0xc7], 0, base, at);
                            m.buf.extend([0; 4]);
                        }
                        m.save(0, base, at + 8);
                        set(&mut plain, o.c, true);
                    }
                    Do::AddInt if register(o.a()) => {
                        (f.n[0], f.n[1], f.n[2]) = (off(o.a()), o.b as i32 as i64, off(o.c));
                        m.put("add_int", y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::Allocate => {
                        let few = o.a() <= 8;
                        m.wide(12, o.a() as u64);
                        m.share("allocate", !few as usize, 0, Other::One, true);
                        for y in 0..if few { o.a() as i64 } else { 0 } {
                            m.mem(true, &[0xc7], 0, 6, y * 16);
                            m.buf.extend((kind::NIL as u32).to_le_bytes());
                        }
                        plain.y = (1u128 << o.a().min(127)) - 1;
                        frame = Some(o.a());
                    }
                    Do::Deallocate => { m.share("deallocate", empty(&plain), 0, Other::One, true); (plain.y, frame) = (0, None); }
                    Do::Return => { m.share("return", 0, 0, Other::One, false); follows = false; }
                    Do::Leave => { m.share("leave_return", empty(&plain), 0, Other::One, false); follows = false; }
                    // The piece goes on for all the frames of this same operation.
                    Do::PutLists => { m.share("put_lists", y(o.a()) + if o.a() & LAST != 0 { 2 } else { 0 }, 0, Other::One, false); follows = false; }
                    Do::Call | Do::CallOnly | Do::CallLast => {
                        let known = o.native() as *const Op;
                        // SAFETY: operations of this module, that are there while its code is.
                        let itself = !known.is_null() && known == &c.pieces[piece][first] as *const Op;
                        if itself && o.code == Do::CallOnly {
                            f.fail = first as u32;
                            m.op = first as u32;
                            f.other = Other::Leave;
                            m.put("again", 0, f);
                        } else {
                            // SAFETY: as above.
                            let native = if itself { None } else if !known.is_null() && unsafe { (*known).code } == Do::Native { Some(unsafe { (*known).native() }) } else { None };
                            if itself || native.is_some() { m.put("count", 0, Fill { other: Other::Leave, ..f }); }
                            if o.code == Do::Call { m.back(i + 1, mod_id, o.pc() + 1); }
                            // A loop that would give its frame back and take another one of the same size goes on in this one,
                            // if what comes before is a few tests and the next element of a list. When one of them is not
                            // as expected, nothing was done yet.
                            if let (true, Do::CallLast, Some(size @ 0..=8)) = (itself, o.code, frame) { if let Some((path, taken, to)) = way(&ops, first, size) {
                                let mut out = vec![];
                                for (at, holds) in path {
                                    let o = ops[at];
                                    let (base, place) = Maker::place(o.a());
                                    let (kind, value) = match o.code { Do::EqAtom | Do::NeAtom => (kind::ATOM, true), Do::EqInt | Do::NeInt => (kind::INT, true), _ => (o.b.trailing_zeros() as u8, false) };
                                    let same = holds != matches!(o.code, Do::NeAtom | Do::NeInt);
                                    m.kind(base, place, kind);
                                    if same || !value { m.other(if same { 5 } else { 4 }, &mut out); }
                                    if value {
                                        let skip = m.buf.len();
                                        if !same { m.buf.extend([0x75, 0]); }
                                        if kind == kind::ATOM { m.compare(false, base, place + 4, o.b as i32); } else { m.compare(true, base, place + 8, o.b as i32); }
                                        m.other(if same { 5 } else { 4 }, &mut out);
                                        if !same { m.buf[skip + 1] = (m.buf.len() - skip - 2) as u8; }
                                    }
                                }
                                if let Some(at) = taken {
                                    let o = ops[at];
                                    m.op = at as u32;
                                    m.uncons(&o, false, false, Other::Fail);
                                    m.op = i as u32;
                                    m.other(2, &mut out);
                                }
                                for y in 0..size {
                                    if plain.y >> y & 1 == 0 { m.old(6, y as i64 * 16); }
                                    m.mem(true, &[0xc7], 0, 6, y as i64 * 16);
                                    m.buf.extend((kind::NIL as u32).to_le_bytes());
                                }
                                m.jump(to as u32);
                                let here = m.buf.len();
                                for from in out { m.patch(from, here); }
                            } }
                            if o.code == Do::CallLast && !known.is_null() { m.share("deallocate", empty(&plain), 0, Other::One, true); }
                            if itself { m.jump(first as u32); } else if let Some(to) = native { m.go(to); } else if known.is_null() {
                                // The first time the interpreter finds it, and leaves it in the operation.
                                m.share("call_late", match o.code { Do::Call => 0, Do::CallOnly => 1, _ => 2 }, 0, Other::One, false);
                            } else {
                                f.q = [known as u64, mod_id as u64, 0, 0, 0, 0];
                                m.put("call", 0, f);
                            }
                        }
                        follows = false;
                    }
                    Do::CallExt => {
                        let l = c.links[o.c as usize].get();
                        if l.version == self.code_version && l.bif.is_some() {
                            m.help(if o.flag == 2 { 4 } else { 0 }, o.code, Other::One, NONE);
                        } else {
                            if o.flag == 0 { m.back(i + 1, mod_id, o.b as usize + 1); }
                            m.links(c);
                            m.share("call_other", o.flag as usize + if o.flag == 2 { empty(&plain) } else { 0 }, 0, Other::One, false);
                            follows = o.flag != 0;
                        }
                    }
                    Do::CallFun if register(o.a()) => {
                        if o.flag == 0 { m.back(i + 1, mod_id, o.b as usize + 1); }
                        m.links(c);
                        m.share("call_fun", y(o.a()) * 4 + o.flag as usize + if o.flag == 2 { empty(&plain) } else { 0 }, 0, Other::One, false);
                        // After a BIF.
                        follows = o.flag != 0;
                    }
                    Do::Select if register(o.a()) => {
                        let s = &c.selects[o.b as usize];
                        if s.keys.len() <= 512 && s.keys.iter().all(|k| *k as i32 as i64 == *k) && branches && s.to.iter().all(|t| *t != RAISES) {
                            (f.n[0], f.n[1]) = (off(o.a()), if s.atoms { kind::ATOM } else { kind::INT } as i64);
                            m.put("is_kind", y(o.a()), f);
                            if s.keys.len() > 8 {
                                // They are in order: half of them go away with each one.
                                let (base, at) = Maker::place(o.a());
                                if s.atoms { m.mem(false, &[0x8b], 11, base, at + 4); } else { m.load(11, base, at + 8); }
                                let (first, all) = (s.keys[0], (s.keys[s.keys.len() - 1] - s.keys[0] + 1) as usize);
                                let table = !s.atoms && all <= s.keys.len() * 4;
                                if table {
                                    // sub r11, first; cmp r11, all; jae; lea r10, [rip + table + 4]; lea r10, [r10 + r11 * 4];
                                    // movsxd r11, [r10 - 4]; add r10, r11; jmp r10. The table has distances, each one from its end.
                                    m.buf.extend([0x49, 0x81, 0xeb]);
                                    m.buf.extend((first as i32).to_le_bytes());
                                    m.buf.extend([0x49, 0x81, 0xfb]);
                                    m.buf.extend((all as i32).to_le_bytes());
                                    m.fails(3, &Fill { fail: index(i, o.jump()) as u32, ..f });
                                    m.buf.extend([0x4c, 0x8d, 0x15, 18, 0, 0, 0, 0x4f, 0x8d, 0x14, 0x9a, 0x4d, 0x63, 0x5a, 0xfc, 0x4d, 0x01, 0xda, 0x41, 0xff, 0xe2]);
                                    let mut keys = s.keys.iter().zip(&s.to).peekable();
                                    for n in first..first + all as i64 {
                                        let to = keys.next_if(|(k, _)| **k == n).map_or(o.jump(), |(_, to)| *to);
                                        m.fails.push((m.buf.len(), index(i, to) as u32));
                                        m.buf.extend([0; 4]);
                                    }
                                }
                                let mut left = if table { vec![] } else { vec![(0, s.keys.len(), None)] };
                                while let Some((from, to, who)) = left.pop() {
                                    if let Some(who) = who { let here = m.buf.len(); m.patch(who, here); }
                                    let half = from + (to - from) / 2;
                                    if from == to { m.jump(index(i, o.jump()) as u32); continue; }
                                    m.buf.extend([if s.atoms { 0x41 } else { 0x49 }, 0x81, 0xfb]);
                                    m.buf.extend((s.keys[half] as i32).to_le_bytes());
                                    m.fails(4, &Fill { fail: index(i, s.to[half]) as u32, ..f });
                                    let mut before = vec![];
                                    if from < half { m.other(if s.atoms { 2 } else { 12 }, &mut before); left.push((from, half, Some(before[0]))); }
                                    left.push((half + 1, to, None));
                                }
                            } else { for (k, to) in s.keys.iter().zip(&s.to) {
                                (f.n[1], f.fail) = (*k, index(i, *to) as u32);
                                m.put(if s.atoms { "to_atom" } else { "to_int" }, y(o.a()), f);
                            }
                            m.jump(index(i, o.jump()) as u32); }
                        } else { m.share("select", y(o.a()), 0, Other::One, false); }
                        follows = false;
                    }
                    Do::SelectArity if register(o.a()) => { m.share("select", 2 + y(o.a()), 0, Other::One, false); follows = false; }
                    Do::BinInt | Do::BinSkip if branches && register(o.a()) && size.is_some_and(|n| n > 0 && (o.code == Do::BinSkip || n % 8 == 0 && n <= 56 && o.flag & 0x16 == 0)) => {
                        let bits = size.unwrap();
                        (f.n[0], f.n[1], f.n[2], f.n[3]) = (off(o.a()), bits, off(o.c), bits / 8);
                        if o.code == Do::BinSkip { m.put("bin_skip", y(o.a()), f); } else {
                            m.put(if bits == 8 { "bin_byte" } else { "bin_int" }, y(o.a()) * 4 + to(&plain, o.c), f);
                            set(&mut plain, o.c, true);
                        }
                    }
                    Do::BinInt if branches && register(o.a()) && size.is_some_and(|n| (1..=56).contains(&n) && o.flag & 0x16 == 0) => {
                        let bits = size.unwrap();
                        (f.n[0], f.n[1], f.n[2], f.n[3]) = (off(o.a()), bits, off(o.c), 64 - bits);
                        m.put("bin_bits", y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::BinUtf8 if branches && register(o.a()) => {
                        (f.n[0], f.n[2]) = (off(o.a()), off(o.c));
                        m.put("bin_utf8", y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::BinNeed | Do::BinEnd if branches && register(o.a()) && (o.code == Do::BinEnd || o.n.is_power_of_two()) => {
                        (f.n[0], f.n[1], f.n[2]) = (off(o.a()), o.b as i64, o.n as i64 - 1);
                        m.put(if o.code == Do::BinEnd { "bin_end" } else { "bin_need" }, y(o.a()), f);
                    }
                    Do::BinPosition if register(o.a()) => {
                        (f.n[0], f.n[2]) = (off(o.a()), off(o.c));
                        m.put("bin_position", y(o.a()) * 4 + to(&plain, o.c), f);
                        set(&mut plain, o.c, true);
                    }
                    Do::BinSeek if register(o.a()) && register(o.b) => {
                        (f.n[0], f.n[1]) = (off(o.a()), off(o.b));
                        m.put("bin_seek", y(o.a()) * 2 + y(o.b), f);
                    }
                    Do::BinStart if branches && register(o.a()) && o.a() == o.c | LAST => {
                        m.help(2 + y(o.a()), o.code, Other::One, f.fail);
                    }
                    Do::PutTuple if (1..=8).contains(&o.n) => {
                        let n = o.n as usize;
                        m.wide(10, 1 | (n as u64) << 32);
                        m.wide(11, memory::block_page(8 + 16 * n) as u64);
                        m.call(kx_tuple as *const () as usize);
                        for (i, from) in c.lists[o.b as usize..][..n].iter().enumerate() {
                            value(&mut m, &mut kept, &plain, *from);
                            m.save(0, 3, 8 + 16 * i as i64);
                            m.save(9, 3, 16 + 16 * i as i64);
                            if *from & 3 != IN_K && *from & LAST != 0 { set(&mut plain, *from, true); }
                        }
                        m.wide(0, kind::TUPLE as u64);
                        m.buf.extend([0x49, 0x89, 0xd9]);
                        m.result(o.c, is_plain(&plain, o.c));
                        set(&mut plain, o.c, false);
                    }
                    // New values in a tuple that nobody else has.
                    Do::SetElements if register(o.a()) && o.a() & LAST != 0 && o.n <= 8
                        && c.lists[o.b as usize..][..o.n as usize].chunks(2).all(|p| int(p[0]).is_some_and(|k| (1..1000).contains(&k)) && p[1] & !LAST != o.a() & !LAST) => {
                        let items = &c.lists[o.b as usize..][..o.n as usize];
                        let (base, at) = Maker::place(o.a());
                        m.kind(base, at, kind::TUPLE);
                        m.leaves(5, &f);
                        m.load(3, base, at + 8);
                        m.compare(false, 3, 0, 1);
                        m.leaves(5, &f);
                        m.compare(false, 3, 4, items.chunks(2).map(|p| int(p[0]).unwrap()).max().unwrap_or(0) as i32);
                        m.leaves(2, &f);
                        for p in items.chunks(2) {
                            value(&mut m, &mut kept, &plain, p[1]);
                            m.replace(3, int(p[0]).unwrap() * 16 - 8, false);
                        }
                        if o.a() & !LAST != o.c {
                            m.wide(0, kind::TUPLE as u64);
                            m.buf.extend([0x49, 0x89, 0xd9]);
                            m.mem(false, &[0xc6], 0, base, at);
                            m.buf.push(kind::NIL);
                            m.result(o.c, false);
                        }
                        set(&mut plain, o.c, false);
                    }
                    code => {
                        if helper(code as u8).is_some() { m.help(branches as usize, code, Other::One, f.fail); } else { m.slow(Other::One); }
                        // Whatever it wrote.
                        if matches!(code, Do::Bif1 | Do::Bif2 | Do::PutTuple | Do::GetMap | Do::PutMap | Do::MakeFun | Do::GetHead | Do::GetTail | Do::MakeBin | Do::BinInt | Do::BinPart
                            | Do::BinRest | Do::BinStart | Do::BinPosition | Do::Mul | Do::And | Do::Or | Do::Xor) { set(&mut plain, o.c, false); }
                        else if !matches!(code, Do::BinSkip | Do::BinSeek | Do::BinNeed | Do::BinEnd | Do::BinString | Do::IsBool | Do::IsBinary | Do::IsFun) { plain = Live::default(); }
                    }
                }
                if matches!(o.code, Do::Call | Do::CallExt | Do::CallFun | Do::Send) { plain.x = 0; }
                if o.code == Do::Trim { (plain, frame) = (Live::default(), None); }
                reached[i] = follows;
                i += 1;
            }
            // Where there is no code, the interpreter goes on.
            let goes = |m: &mut Maker, from: usize, to: u32| if to == NONE { false } else {
                if at[to as usize] != NONE { m.patch(from, at[to as usize] as usize); } else { m.slow.push((from, to, Other::Leave)); }
                true
            };
            for (from, to) in std::mem::take(&mut m.backs) {
                let to = at[to as usize];
                if to == NONE { continue; }
                let native = (m.base + to as usize - m.region) as u64;
                let word = u64::from_le_bytes(m.buf[from..from + 8].try_into().unwrap()) | native << 42;
                m.buf[from..from + 8].copy_from_slice(&word.to_le_bytes());
            }
            for (from, to) in std::mem::take(&mut m.fails) { if !goes(&mut m, from, to) { return None; } }
            let mut done: HashMap<(u32, Other), usize> = HashMap::new();
            while let Some((from, op, other)) = m.slow.pop() {
                let stub = if let Some(stub) = done.get(&(op, other)) { *stub } else {
                    let stub = m.buf.len();
                    done.insert((op, other), stub);
                    m.op = op;
                    if let Other::Help(code, test) = other {
                        // What it does not know either goes to the interpreter, and what comes next supposes the result
                        // that it gives.
                        let to = if test { index(op as usize, ops[op as usize].jump()) as u32 } else { NONE };
                        m.share("help", test as usize, code, Other::Leave, true);
                        if test { m.buf.extend([0x0f, 0x82]); let from = m.buf.len(); m.buf.extend([0; 4]); goes(&mut m, from, to); }
                        m.buf.push(0xe9);
                        let from = m.buf.len();
                        m.buf.extend([0; 4]);
                        goes(&mut m, from, op + 1);
                    } else {
                        m.this(op);
                        m.buf.push(0xe9);
                        let to = (if other == Other::Leave { m.ends.out } else { m.ends.one }) as i64 - (m.base + m.buf.len()) as i64 - 4;
                        m.buf.extend((to as i32).to_le_bytes());
                    }
                    stub
                };
                m.patch(from, stub);
            }
            // The shared ones that nobody used before.
            let mut new = vec![];
            for (from, key) in std::mem::take(&mut m.shared) {
                let known = j.shared.get(&key).or_else(|| new.iter().find(|n: &&(Shared, usize)| n.0 == key).map(|n| &n.1)).copied();
                let to = known.unwrap_or_else(|| { let to = m.put_shared(key, m.buf[from - 1] == 0xe8); new.push((key, to)); to });
                m.patch(from, to.wrapping_sub(m.base));
            }
            let (code, base) = (m.buf, m.base);
            if self.jit.used + code.len() > self.jit.size {
                // Full. When so many others run a lot, the program does something else now, as a server after its start: all
                // of it goes away, and what is still used comes back.
                self.jit.refused += 1;
                if self.jit.refused == 64 { self.drop_machine_code(); }
                return None;
            }
            if !self.jit.write(&code) { return None; }
            self.jit.shared.extend(new);
            // From now on, who gets to these operations goes to the code.
            let c = self.modules[mod_id].compact.as_deref_mut()?;
            c.place(&ops, piece as u32);
            for i in 0..n {
                if entry[i] && at[i] != NONE {
                    let to = (base + at[i] as usize) as u64;
                    // SAFETY: the interpreter reads operations through pointers, and nothing else holds them now.
                    unsafe {
                        let o = c.pieces[piece].as_ptr().add(i) as *mut Op;
                        std::ptr::write_volatile(o, Op { code: Do::Native, ..ops[i].with(to) });
                    }
                }
            }
            self.jit.pieces.push(Piece { ops, mod_id, at: at.into(), base, _constants: kept });
            Some(())
        }
    }

    /// The pieces of machine code. This is compiled apart, and only boot/kylix_stencils.erl sees the result.
    #[cfg(stencils)]
    pub mod stencils {
        use super::*;
        use super::loc::*;
        use std::arch::asm;

        // The holes: numbers, wide numbers and where to go. For the compiler a number is an address, and so never 0:
        // it has to be right when it is only added or compared with what is not known.
        extern "C" { static KX_N0: u8; static KX_N1: u8; static KX_N2: u8; static KX_N3: u8; }
        extern "C" { static KX_Q0: u8; static KX_Q1: u8; static KX_Q2: u8; static KX_Q3: u8; }
        const FREE: Free = Free::uninit();
        extern "rust-preserve-none" {
            fn kx_next(_: Free, _: Free, _: Free, _: Free, x: *mut Term, y: *mut Term, p: *mut Process, budget: u64, vm: *mut Vm, z: u64) -> *const Op;
            fn kx_fail(_: Free, _: Free, _: Free, _: Free, x: *mut Term, y: *mut Term, p: *mut Process, budget: u64, vm: *mut Vm, z: u64) -> *const Op;
            fn kx_slow(_: Free, _: Free, _: Free, _: Free, x: *mut Term, y: *mut Term, p: *mut Process, budget: u64, vm: *mut Vm, z: u64) -> *const Op;
        }
        extern "C" { fn kx_one(vm: *mut Vm, ip: u64, budget: u64) -> Code; }

        macro_rules! n { ($n:ident) => { (&raw const $n) as usize }; }
        macro_rules! q { ($q:ident) => {{ let v: u64; asm!("movabs {v}, offset {q}", v = out(reg) v, q = sym $q, options(pure, nomem, nostack, preserves_flags)); v }}; }

        /// A piece, and its name in the table.
        macro_rules! piece {
        ($name:ident [$($g:ident),*] |$x:ident, $y:ident, $p:ident, $budget:ident, $vm:ident, $z:ident| $body:block) => { piece!($name [$($g),*] |_code; $x, $y, $p, $budget, $vm, $z| $body); };
        // With what the one who comes here put in r12.
        ($name:ident [$($g:ident),*] |$more:ident; $x:ident, $y:ident, $p:ident, $budget:ident, $vm:ident, $z:ident| $body:block) => {
            #[allow(unused_variables, unused_mut, unused_macros, unreachable_code)]
            unsafe extern "rust-preserve-none" fn $name<$(const $g: u8),*>($more: Free, _: Free, _: Free, _: Free, $x: *mut Term, mut $y: *mut Term, $p: *mut Process, mut $budget: u64, $vm: *mut Vm, $z: u64) -> *const Op {
                macro_rules! next { () => { return kx_next(FREE, FREE, FREE, FREE, $x, $y, $p, $budget, $vm, $z) }; }
                macro_rules! fail { () => { return kx_fail(FREE, FREE, FREE, FREE, $x, $y, $p, $budget, $vm, $z) }; }
                macro_rules! slow { () => { return kx_slow(FREE, FREE, FREE, FREE, $x, $y, $p, $budget, $vm, $z) }; }
                macro_rules! test { ($e:expr) => { if $e { next!() } else { fail!() } }; }
                $body
            }
        }; }

        macro_rules! family { ($name:ident, $n:expr, [$($f:expr),* $(,)?]) => { #[no_mangle] pub static $name: [Code; $n] = [$($f),*]; }; }

        #[inline(always)]
        unsafe fn place<const L: u8>(x: *mut Term, y: *mut Term, off: usize) -> *mut Term { (if L & 1 == 0 { x } else { y }).wrapping_byte_add(off) }
        /// The operation of a shared piece: `at` gives where its operands are.
        #[inline(always)]
        unsafe fn this(z: u64) -> &'static Op { &*((z << 16 >> 16) as *const Op) }
        #[inline(always)]
        unsafe fn at<const L: u8>(x: *mut Term, y: *mut Term, o: Operand) -> *mut Term { place::<L>(x, y, (o & !15) as usize) }
        #[inline(always)]
        unsafe fn module_of(vm: *mut Vm, z: u64) -> usize { (*(&(*vm).jit.pieces).as_ptr().add((z >> 48) as usize)).mod_id }
        /// The code of a module that runs, and so has it.
        #[inline(always)]
        unsafe fn code_of(vm: *mut Vm, m: usize) -> &'static Compact { (*(&(*vm).modules).as_ptr().add(m)).compact.as_deref().unwrap_unchecked() }
        #[inline(always)]
        unsafe fn clear(t: *mut Term) { *(t as *mut u64) = kind::NIL as u64; }
        #[inline(always)]
        unsafe fn retain(v: Raw) {
            if v[0] as u8 == kind::CONS { let row = q!(KX_ROWS) as *mut [u32; 4]; (*row.wrapping_add(v[1] as u32 as usize))[0] += 1; } else { *(v[1] as *mut u32) += 1; }
        }
        extern "C" { static KX_ROWS: u8; fn kx_release(); fn kx_cons(); }
        // These two align the stack themselves, and the pieces are compiled without a red zone: they have nothing to do
        // with the stack for a call that most of the times is not done.
        #[inline(always)]
        unsafe fn release(v: Raw) { asm!("call {f}", f = sym kx_release, inout("r10") v[0] => _, inout("r11") v[1] => _,
            out("xmm0") _, out("xmm1") _, out("xmm2") _, out("xmm3") _, out("xmm4") _, out("xmm5") _, out("xmm6") _, out("xmm7") _,
            out("xmm8") _, out("xmm9") _, out("xmm10") _, out("xmm11") _, out("xmm12") _, out("xmm13") _, out("xmm14") _, out("xmm15") _, options(nostack)); }
        /// Whether what is there has an owner to discount. Only one byte is read: a value that was taken left only
        /// this one written, and to read more than that a processor waits until it is in the cache.
        #[inline(always)]
        unsafe fn owns(t: *const Term) -> bool { (t as *const u8).read_volatile() >= kind::CONS }
        #[inline(always)]
        unsafe fn put<const D: u8>(to: *mut Term, v: Raw) {
            if D >= XP || !owns(to) { Term::store(to, v); return; }
            let old = Term::load(to);
            Term::store(to, v);
            release(old);
        }
        /// The value of the operand, for who will keep it.
        #[inline(always)]
        unsafe fn take<const L: u8>(from: *mut Term) -> Raw {
            let v = Term::load(from);
            if L < XP && v[0] as u8 >= kind::CONS { retain(v); }
            if L >= XL && v[0] as u8 >= kind::CONS { clear(from); }
            v
        }
        /// An operand that is a number: a register, a small integer or a float.
        #[inline(always)]
        unsafe fn number<const L: u8>(x: *mut Term, y: *mut Term) -> Raw {
            if L >= 2 { [if L == 2 { kind::INT } else { kind::FLOAT } as u64, q!(KX_Q3)] } else { Term::load(place::<L>(x, y, n!(KX_N1))) }
        }

        macro_rules! d4 { ($f:ident; $($a:tt),*) => { [$f::<$($a,)* 0>, $f::<$($a,)* 1>, $f::<$($a,)* 2>, $f::<$($a,)* 3>] }; }

        #[inline(always)]
        unsafe fn kind_at(t: *const Term) -> u32 { *(t as *const u8) as u32 }
        piece!(op_kind [A] |x, y, p, budget, vm, z| { test!(n!(KX_N1) as u32 >> kind_at(place::<A>(x, y, n!(KX_N0))) & 1 != 0) });
        family!(kx_f_kind, 2, [op_kind::<0>, op_kind::<1>]);
        // Of a select: jump if it is this one.
        piece!(op_is_kind [A] |x, y, p, budget, vm, z| { test!(kind_at(place::<A>(x, y, n!(KX_N0))) == n!(KX_N1) as u32) });
        family!(kx_f_is_kind, 2, [op_is_kind::<0>, op_is_kind::<1>]);
        piece!(op_to_atom [A] |x, y, p, budget, vm, z| { test!(*(place::<A>(x, y, n!(KX_N0)) as *const u32).add(1) != n!(KX_N1) as u32) });
        family!(kx_f_to_atom, 2, [op_to_atom::<0>, op_to_atom::<1>]);
        piece!(op_to_int [A] |x, y, p, budget, vm, z| { test!(*(place::<A>(x, y, n!(KX_N0)) as *const i64).add(1) != n!(KX_N1) as i32 as i64) });
        family!(kx_f_to_int, 2, [op_to_int::<0>, op_to_int::<1>]);

        // A select with many: the code has to be found.
        piece!(op_select [A, ARITY] |x, y, p, budget, vm, z| {
            let (o, piece) = (this(z), &*(&(*vm).jit.pieces).as_ptr().add((z >> 48) as usize));
            let s = &*(&code_of(vm, piece.mod_id).selects).as_ptr().add(o.b as usize);
            let v = Term::load(at::<A>(x, y, o.a()));
            let mut to = o.to();
            let key = match v[0] as u8 {
                kind::INT if ARITY == 0 && !s.atoms => Some(v[1] as i64),
                kind::ATOM if ARITY == 0 && s.atoms => Some((v[0] >> 32) as i64),
                kind::TUPLE if ARITY == 1 => Some(*(v[1] as *const u32).add(1) as i64),
                _ => None,
            };
            if let Some(key) = key {
                // The first that is not before the key. Those with few are not in order.
                let (keys, mut from, mut n) = (s.keys.as_ptr(), 0, s.keys.len());
                if n <= 8 { while from < n && *keys.add(from) != key { from += 1; } }
                else { while n > 0 { let half = n / 2; if *keys.add(from + half) < key { from += half + 1; n -= half + 1; } else { n = half; } } }
                if from < s.keys.len() && *keys.add(from) == key { to = *s.to.as_ptr().add(from); }
            }
            if to == RAISES { slow!() }
            let i = (o as *const Op as usize - piece.ops.as_ptr() as usize) / std::mem::size_of::<Op>();
            let code = piece.base + *piece.at.as_ptr().add((i as i64 + to as i32 as i64) as usize) as usize;
            std::mem::transmute::<usize, Code>(code)(FREE, FREE, FREE, FREE, x, y, p, budget, vm, z)
        });
        family!(kx_f_select, 4, [op_select::<0, 0>, op_select::<1, 0>, op_select::<0, 1>, op_select::<1, 1>]);

        /// Whether two terms are the same one, when one of them is an atom or [], or they are in the same place.
        #[inline(always)]
        fn simple(a: Raw, b: Raw) -> Option<bool> {
            let (k, l) = (a[0] as u8, b[0] as u8);
            if k == kind::ATOM || l == kind::ATOM { return Some(k == l && a[0] >> 32 == b[0] >> 32); }
            if k == kind::NIL || l == kind::NIL { return Some(k == l); }
            if k == l && k >= kind::CONS && a[1] == b[1] { return Some(true); }
            None
        }
        piece!(op_compare [A, B, OP] |x, y, p, budget, vm, z| {
            let (a, b) = (Term::load(place::<A>(x, y, n!(KX_N0))), number::<B>(x, y));
            if (a[0] | b[0]) as u8 != kind::INT {
                if OP >= 2 && B < 2 { if let Some(is) = simple(a, b) { test!(is == (OP == 2)) } }
                slow!()
            }
            let (a, b) = (a[1] as i64, b[1] as i64);
            test!(match OP { 0 => a < b, 1 => a >= b, 2 => a == b, _ => a != b })
        });
        macro_rules! compare { ($name:ident, $op:literal) => { family!($name, 6, [op_compare::<0, 0, $op>, op_compare::<0, 1, $op>, op_compare::<0, 2, $op>, op_compare::<1, 0, $op>, op_compare::<1, 1, $op>, op_compare::<1, 2, $op>]); }; }
        compare!(kx_f_lt, 0); compare!(kx_f_ge, 1); compare!(kx_f_eq, 2); compare!(kx_f_ne, 3);
        // A constant and then a register: n < X and n >= X.
        piece!(op_than [B, OP] |x, y, p, budget, vm, z| {
            let b = Term::load(place::<B>(x, y, n!(KX_N0)));
            if b[0] as u8 != kind::INT { slow!() }
            test!((q!(KX_Q3) as i64) < b[1] as i64 && OP == 0 || q!(KX_Q3) as i64 >= b[1] as i64 && OP == 1)
        });
        family!(kx_f_gt_than, 2, [op_than::<0, 0>, op_than::<1, 0>]);
        family!(kx_f_le_than, 2, [op_than::<0, 1>, op_than::<1, 1>]);

        // A tuple is its count, its length and its elements.
        piece!(op_element [A, TAKE, D] |x, y, p, budget, vm, z| {
            let o = this(z);
            let from = if TAKE == 2 { at::<A>(x, y, o.a()) } else { place::<A>(x, y, n!(KX_N0)) };
            let t = Term::load(from);
            if t[0] as u8 != kind::TUPLE || *(t[1] as *const u32).add(1) <= (if TAKE == 2 { o.b } else { n!(KX_N3) as u32 }) { slow!() }
            let e = (t[1] as *mut Term).wrapping_byte_add(if TAKE == 2 { o.b as usize * 16 + 8 } else { n!(KX_N1) });
            let v = Term::load(e);
            // The last one to use the tuple, or this field of it, takes what is there.
            if v[0] as u8 >= kind::CONS { if TAKE > 0 && *(t[1] as *const u32) == 1 { clear(e); } else { retain(v); } }
            if TAKE == 2 { clear(from); release(t); }
            put::<D>(if TAKE == 2 { at::<D>(x, y, o.c) } else { place::<D>(x, y, n!(KX_N2)) }, v);
            next!()
        });
        #[no_mangle] pub static kx_f_element: [[Code; 4]; 2] = [d4!(op_element; 0, 0), d4!(op_element; 1, 0)];
        #[no_mangle] pub static kx_f_last_element: [[Code; 4]; 2] = [d4!(op_element; 0, 2), d4!(op_element; 1, 2)];
        #[no_mangle] pub static kx_f_take_element: [[Code; 4]; 2] = [d4!(op_element; 0, 1), d4!(op_element; 1, 1)];

        piece!(op_element_at [I, A, D] |x, y, p, budget, vm, z| {
            let (i, t) = (Term::load(place::<I>(x, y, n!(KX_N1))), Term::load(place::<A>(x, y, n!(KX_N0))));
            if i[0] as u8 != kind::INT || t[0] as u8 != kind::TUPLE || i[1].wrapping_sub(1) >= *(t[1] as *const u32).add(1) as u64 { slow!() }
            let v = Term::load((t[1] as *const Term).wrapping_byte_add(i[1] as usize * 16 - 8));
            if v[0] as u8 >= kind::CONS { retain(v); }
            put::<D>(place::<D>(x, y, n!(KX_N2)), v);
            next!()
        });
        #[no_mangle] pub static kx_f_element_at: [[Code; 4]; 4] = [d4!(op_element_at; 0, 0), d4!(op_element_at; 0, 1), d4!(op_element_at; 1, 0), d4!(op_element_at; 1, 1)];
        // In a constant, as a table.
        piece!(op_element_in [I, D] |x, y, p, budget, vm, z| {
            let (i, t) = (Term::load(place::<I>(x, y, n!(KX_N1))), q!(KX_Q3));
            if i[0] as u8 != kind::INT || i[1].wrapping_sub(1) >= *(t as *const u32).add(1) as u64 { slow!() }
            let v = Term::load((t as *const Term).wrapping_byte_add(i[1] as usize * 16 - 8));
            if v[0] as u8 >= kind::CONS { retain(v); }
            put::<D>(place::<D>(x, y, n!(KX_N2)), v);
            next!()
        });
        #[no_mangle] pub static kx_f_element_in: [[Code; 4]; 2] = [d4!(op_element_in; 0), d4!(op_element_in; 1)];
        #[inline(always)]
        fn truth(is: bool) -> Raw { [kind::ATOM as u64 | (if is { atom::TRUE } else { atom::FALSE } as u64) << 32, 0] }
        // Kinds of a term, and sizes.
        piece!(op_bif1 [HOW, A, D] |x, y, p, budget, vm, z| {
            let v = Term::load(place::<A>(x, y, n!(KX_N0)));
            let (k, second) = (v[0] as u8, (v[1] as *const u32).wrapping_add(1));
            let r = match HOW {
                0 => truth(n!(KX_N1) as u32 >> k as u32 & 1 != 0),
                1 => { let a = (v[0] >> 32) as AtomId; if k != kind::ATOM || a != atom::TRUE && a != atom::FALSE { slow!() } truth(a == atom::FALSE) }
                2 => { if k != kind::TUPLE { slow!() } [kind::INT as u64, *second as u64] }
                3 => { if k != kind::BIN || *second == SLICE { slow!() } [kind::INT as u64, (*second as u64 + 7) / 8] }
                _ => {
                    let Term::Map(m) = &*(&raw const v as *const Term) else { slow!() };
                    [kind::INT as u64, match &**m { TermMap::Few(v) => v.len(), TermMap::Many(n) => n.size } as u64]
                }
            };
            put::<D>(place::<D>(x, y, n!(KX_N2)), r);
            next!()
        });
        #[no_mangle] pub static kx_f_is_of: [[Code; 4]; 2] = [d4!(op_bif1; 0, 0), d4!(op_bif1; 0, 1)];
        #[no_mangle] pub static kx_f_not: [[Code; 4]; 2] = [d4!(op_bif1; 1, 0), d4!(op_bif1; 1, 1)];
        #[no_mangle] pub static kx_f_tuple_size: [[Code; 4]; 2] = [d4!(op_bif1; 2, 0), d4!(op_bif1; 2, 1)];
        #[no_mangle] pub static kx_f_byte_size: [[Code; 4]; 2] = [d4!(op_bif1; 3, 0), d4!(op_bif1; 3, 1)];
        #[no_mangle] pub static kx_f_map_size: [[Code; 4]; 2] = [d4!(op_bif1; 4, 0), d4!(op_bif1; 4, 1)];
        // =:=, =/=, <, =<, > and >= of integers, and the first two of atoms.
        piece!(op_truth [OP, A, B, D] |x, y, p, budget, vm, z| {
            let a = Term::load(place::<A>(x, y, n!(KX_N0)));
            let b = if B == 3 { [kind::ATOM as u64 | q!(KX_Q3) << 32, 0] } else { number::<B>(x, y) };
            let is = if (a[0] | b[0]) as u8 == kind::INT {
                let (a, b) = (a[1] as i64, b[1] as i64);
                match OP { 0 => a == b, 1 => a != b, 2 => a < b, 3 => a <= b, 4 => a > b, _ => a >= b }
            } else {
                if OP > 1 { slow!() }
                let Some(is) = simple(a, b) else { slow!() };
                is == (OP == 0)
            };
            put::<D>(place::<D>(x, y, n!(KX_N2)), truth(is));
            next!()
        });
        macro_rules! truths { ($($op:tt)*) => { [$([[[op_truth::<$op, 0, 0, 0>, op_truth::<$op, 0, 0, 1>], [op_truth::<$op, 0, 1, 0>, op_truth::<$op, 0, 1, 1>], [op_truth::<$op, 0, 2, 0>, op_truth::<$op, 0, 2, 1>], [op_truth::<{ $op & 1 }, 0, 3, 0>, op_truth::<{ $op & 1 }, 0, 3, 1>]],
            [[op_truth::<$op, 1, 0, 0>, op_truth::<$op, 1, 0, 1>], [op_truth::<$op, 1, 1, 0>, op_truth::<$op, 1, 1, 1>], [op_truth::<$op, 1, 2, 0>, op_truth::<$op, 1, 2, 1>], [op_truth::<{ $op & 1 }, 1, 3, 0>, op_truth::<{ $op & 1 }, 1, 3, 1>]]]),*] }; }
        #[no_mangle] pub static kx_f_truth: [[[[Code; 2]; 4]; 2]; 6] = truths!(0 1 2 3 4 5);
        piece!(op_is_fun [A] |x, y, p, budget, vm, z| {
            let Term::Fun(f) = &*place::<A>(x, y, n!(KX_N0)) else { fail!() };
            test!(f.arity() == n!(KX_N1))
        });
        family!(kx_f_is_fun, 2, [op_is_fun::<0>, op_is_fun::<1>]);
        // An atom in a map with few entries.
        piece!(op_key [HOW, A, D] |x, y, p, budget, vm, z| {
            let Term::Map(m) = &*place::<A>(x, y, n!(KX_N0)) else { slow!() };
            let TermMap::Few(entries) = &**m else { slow!() };
            let (mut e, end, key) = (entries.as_ptr(), entries.as_ptr().wrapping_add(entries.len()), kind::ATOM as u64 | q!(KX_Q3) << 32);
            while e < end {
                // What is between the kind and the number of an atom is not used.
                if *(e as *const u64) & 0xffff_ffff_0000_00ff == key {
                    let v = if HOW == 1 { truth(true) } else { Term::load(&(*e).1) };
                    if v[0] as u8 >= kind::CONS { retain(v); }
                    put::<D>(place::<D>(x, y, n!(KX_N2)), v);
                    next!()
                }
                e = e.wrapping_add(1);
            }
            if HOW == 1 { put::<D>(place::<D>(x, y, n!(KX_N2)), truth(false)); next!() }
            fail!()
        });
        // An atom or an integer that is in a register.
        piece!(op_key_in [A, B, D] |x, y, p, budget, vm, z| {
            let Term::Map(m) = &*place::<A>(x, y, n!(KX_N0)) else { slow!() };
            let TermMap::Few(entries) = &**m else { slow!() };
            let key = Term::load(place::<B>(x, y, n!(KX_N1)));
            let (mut e, end) = (entries.as_ptr(), entries.as_ptr().wrapping_add(entries.len()));
            let int = key[0] as u8 == kind::INT;
            if !int && key[0] as u8 != kind::ATOM { slow!() }
            let atom = key[0] & 0xffff_ffff_0000_00ff;
            while e < end {
                let k = Term::load(e as *const Term);
                if if int { k[1] == key[1] && k[0] as u8 == kind::INT } else { k[0] & 0xffff_ffff_0000_00ff == atom } {
                    let v = Term::load(&(*e).1);
                    if v[0] as u8 >= kind::CONS { retain(v); }
                    put::<D>(place::<D>(x, y, n!(KX_N2)), v);
                    next!()
                }
                e = e.wrapping_add(1);
            }
            fail!()
        });
        family!(kx_f_get_key_in, 8, [op_key_in::<0, 0, 0>, op_key_in::<0, 0, 1>, op_key_in::<0, 1, 0>, op_key_in::<0, 1, 1>, op_key_in::<1, 0, 0>, op_key_in::<1, 0, 1>, op_key_in::<1, 1, 0>, op_key_in::<1, 1, 1>]);
        family!(kx_f_get_key, 4, [op_key::<0, 0, 0>, op_key::<0, 0, 1>, op_key::<0, 1, 0>, op_key::<0, 1, 1>]);
        family!(kx_f_has_key, 4, [op_key::<1, 0, 0>, op_key::<1, 0, 1>, op_key::<1, 1, 0>, op_key::<1, 1, 1>]);

        /// As `list::Row`.
        #[repr(C)]
        struct Row { count: u32, len: u8, cap: u8, text: u8, time: u8, data: u64 }
        const VALUE: u64 = (1 << 60) - 1;
        #[inline(always)]
        unsafe fn unword(w: u64) -> Raw {
            let tag = (w >> 60) as u8;
            if tag == kind::INT { [0, ((w << 4) as i64 >> 4) as u64] } else if tag == kind::ATOM { [kind::ATOM as u64 | w << 32, 0] } else { [tag as u64, w & VALUE] }
        }
        piece!(op_get_list [A, LAST, H, T] |x, y, p, budget, vm, z| {
            let o = this(z);
            let from = at::<A>(x, y, o.a());
            let v = Term::load(from);
            if v[0] as u8 != kind::CONS { slow!() }
            let (row, left) = (&mut *(q!(KX_ROWS) as *mut Row).wrapping_add(v[1] as u32 as usize), (v[1] >> 32) as usize);
            let block = row.data as *const u64;
            let w = if row.text != 0 {
                let bytes = if row.cap == 0 { &raw const row.data as *const u8 } else { block.wrapping_add(1) as *const u8 };
                *bytes.wrapping_add(left - 1) as u64
            } else if row.cap == 0 { row.data } else { *block.wrapping_add(left) };
            // A float, or an integer of more than 60 bits.
            if w >> 60 == kind::FLOAT as u64 { slow!() }
            let head = unword(w);
            let alone = LAST != 0 && row.count == 1;
            if left > 1 {
                if alone {
                    if row.len as usize != left { slow!() }
                    row.len -= 1;
                } else {
                    if LAST == 0 { row.count += 1; }
                    if head[0] as u8 >= kind::CONS { retain(head); }
                }
                if LAST != 0 { clear(from); }
                put::<H>(at::<H>(x, y, o.b), head);
                put::<T>(at::<T>(x, y, o.c), [kind::CONS as u64, v[1] - (1 << 32)]);
                next!()
            }
            let tail = if row.cap == 0 { (kind::NIL as u64) << 60 } else { *block };
            if tail >> 60 == kind::FLOAT as u64 { slow!() }
            let tail = unword(tail);
            if head[0] as u8 >= kind::CONS { retain(head); }
            if tail[0] as u8 >= kind::CONS { retain(tail); }
            // It was the last cell of the block, and maybe the last to need it.
            if LAST != 0 { clear(from); release(v); }
            put::<H>(at::<H>(x, y, o.b), head);
            put::<T>(at::<T>(x, y, o.c), tail);
            next!()
        });
        macro_rules! ht { ($a:tt, $l:tt) => { [op_get_list::<$a, $l, 0, 0>, op_get_list::<$a, $l, 0, 1>, op_get_list::<$a, $l, 1, 0>, op_get_list::<$a, $l, 1, 1>] }; }
        #[no_mangle] pub static kx_f_get_list: [[Code; 4]; 4] = [ht!(0, 0), ht!(1, 0), ht!(0, 1), ht!(1, 1)];

        piece!(op_get_part [A, LAST, TAIL, D] |x, y, p, budget, vm, z| {
            let o = this(z);
            let from = at::<A>(x, y, o.a());
            let v = Term::load(from);
            if v[0] as u8 != kind::CONS { slow!() }
            let (row, left) = (&*(q!(KX_ROWS) as *const Row).wrapping_add(v[1] as u32 as usize), (v[1] >> 32) as usize);
            let block = row.data as *const u64;
            let part = if TAIL == 1 && left > 1 { [kind::CONS as u64, v[1] - (1 << 32)] } else {
                let w = if TAIL == 1 { if row.cap == 0 { (kind::NIL as u64) << 60 } else { *block } } else if row.text != 0 {
                    let bytes = if row.cap == 0 { &raw const row.data as *const u8 } else { block.wrapping_add(1) as *const u8 };
                    *bytes.wrapping_add(left - 1) as u64
                } else if row.cap == 0 { row.data } else { *block.wrapping_add(left) };
                if w >> 60 == kind::FLOAT as u64 { slow!() }
                unword(w)
            };
            if part[0] as u8 >= kind::CONS { retain(part); }
            if LAST != 0 { clear(from); release(v); }
            put::<D>(at::<D>(x, y, o.c), part);
            next!()
        });
        macro_rules! part { ($t:tt) => { [[op_get_part::<0, 0, $t, 0>, op_get_part::<0, 0, $t, 1>], [op_get_part::<1, 0, $t, 0>, op_get_part::<1, 0, $t, 1>],
            [op_get_part::<0, 1, $t, 0>, op_get_part::<0, 1, $t, 1>], [op_get_part::<1, 1, $t, 0>, op_get_part::<1, 1, $t, 1>]] }; }
        #[no_mangle] pub static kx_f_get_head: [[Code; 2]; 4] = part!(0);
        #[no_mangle] pub static kx_f_get_tail: [[Code; 2]; 4] = part!(1);
        piece!(op_swap [A, B] |x, y, p, budget, vm, z| {
            let (a, b) = (place::<A>(x, y, n!(KX_N0)), place::<B>(x, y, n!(KX_N2)));
            let (v, w) = (Term::load(a), Term::load(b));
            Term::store(a, w);
            Term::store(b, v);
            next!()
        });
        family!(kx_f_swap, 4, [op_swap::<0, 0>, op_swap::<0, 1>, op_swap::<1, 0>, op_swap::<1, 1>]);
        piece!(op_is_bool [A] |x, y, p, budget, vm, z| {
            let v = Term::load(place::<A>(x, y, n!(KX_N0)));
            test!(v[0] as u8 == kind::ATOM && ((v[0] >> 32) as AtomId == atom::TRUE || (v[0] >> 32) as AtomId == atom::FALSE))
        });
        family!(kx_f_is_bool, 2, [op_is_bool::<0>, op_is_bool::<1>]);
        // A binary is its count, its number of bits and its bytes.
        piece!(op_is_binary [A] |x, y, p, budget, vm, z| {
            let v = Term::load(place::<A>(x, y, n!(KX_N0)));
            if v[0] as u8 != kind::BIN { fail!() }
            let bits = *(v[1] as *const u32).add(1);
            if bits == SLICE { slow!() }
            test!(bits % 8 == 0)
        });
        family!(kx_f_is_binary, 2, [op_is_binary::<0>, op_is_binary::<1>]);

        /// Whether a term is a word of a list with no block of its own, and this word.
        #[inline(always)]
        unsafe fn word(v: Raw) -> Option<u64> {
            match v[0] as u8 {
                kind::INT if (v[1] as i64) << 4 >> 4 == v[1] as i64 => Some(v[1] & VALUE),
                kind::ATOM => Some((kind::ATOM as u64) << 60 | v[0] >> 32),
                kind::NIL => Some((kind::NIL as u64) << 60),
                tag @ kind::CONS.. => Some((tag as u64) << 60 | v[1]),
                _ => None,
            }
        }
        /// The words of a cell, or None if one of them is something else.
        #[inline(always)]
        unsafe fn cell(h: Raw, t: Raw) -> Option<(u64, u64)> {
            let t = if t[0] as u8 == kind::CONS { (kind::CONS as u64) << 60 | t[1] } else if t[0] as u8 == kind::NIL { (kind::NIL as u64) << 60 } else { return None };
            Some((word(h)?, t))
        }
        #[inline(always)]
        unsafe fn make_cell((h, t): (u64, u64)) -> Raw {
            let l: u64;
            asm!("call {f}", f = sym kx_cons, inout("r10") h => _, inout("r11") t => _, out("rax") l,
                out("r12") _, out("r13") _, out("r14") _,
                out("xmm0") _, out("xmm1") _, out("xmm2") _, out("xmm3") _, out("xmm4") _, out("xmm5") _, out("xmm6") _, out("xmm7") _,
                out("xmm8") _, out("xmm9") _, out("xmm10") _, out("xmm11") _, out("xmm12") _, out("xmm13") _, out("xmm14") _, out("xmm15") _, options(nostack));
            [kind::CONS as u64, l]
        }
        piece!(op_put_list [A, B, D] |x, y, p, budget, vm, z| {
            // First only a look: the slow case has to find all as it was.
            let o = this(z);
            macro_rules! constants { () => { (&code_of(vm, module_of(vm, z)).constants).as_ptr() as *mut Term }; }
            let a = if A == 6 { constants!().wrapping_byte_add((o.a() & !15) as usize) } else { at::<A>(x, y, o.a()) };
            let b = if B == 6 { constants!().wrapping_byte_add((o.b & !15) as usize) } else { at::<B>(x, y, o.b) };
            let Some(words) = cell(Term::load(a), Term::load(b)) else { slow!() };
            if A == 6 { take::<X>(a); } else { take::<A>(a); }
            if B == 6 { take::<X>(b); } else { take::<B>(b); }
            let l = make_cell(words);
            put::<D>(at::<D>(x, y, o.c), l);
            next!()
        });
        macro_rules! b7 { ($($a:tt)*) => { [$([[op_put_list::<$a, 0, 0>, op_put_list::<$a, 0, 1>], [op_put_list::<$a, 1, 0>, op_put_list::<$a, 1, 1>], [op_put_list::<$a, 2, 0>, op_put_list::<$a, 2, 1>],
            [op_put_list::<$a, 3, 0>, op_put_list::<$a, 3, 1>], [op_put_list::<$a, 4, 0>, op_put_list::<$a, 4, 1>], [op_put_list::<$a, 5, 0>, op_put_list::<$a, 5, 1>], [op_put_list::<$a, 6, 0>, op_put_list::<$a, 6, 1>]]),*] }; }
        #[no_mangle] pub static kx_f_put_list: [[[Code; 2]; 7]; 7] = b7!(0 1 2 3 4 5 6);

        piece!(op_math [A, B, OP, D] |x, y, p, budget, vm, z| {
            let (a, b) = (Term::load(place::<A>(x, y, n!(KX_N0))), number::<B>(x, y));
            let to = place::<D>(x, y, n!(KX_N2));
            if (a[0] | b[0]) as u8 == kind::INT {
                let (a, b) = (a[1] as i64, b[1] as i64);
                let v = match OP { 0 => a.checked_add(b), 1 => a.checked_sub(b), 2 => a.checked_mul(b), 3 => Some(a & b), 4 => Some(a | b), _ => Some(a ^ b) };
                let Some(v) = v else { slow!() };
                put::<D>(to, [kind::INT as u64, v as u64]);
                next!()
            }
            if OP < 3 && B != 2 && a[0] as u8 == kind::FLOAT && b[0] as u8 == kind::FLOAT {
                let (a, b) = (f64::from_bits(a[1]), f64::from_bits(b[1]));
                let v = (match OP { 0 => a + b, 1 => a - b, _ => a * b }).to_bits();
                // Not finite: all the bits of the exponent.
                if v >> 52 & 0x7ff == 0x7ff { slow!() }
                put::<D>(to, [kind::FLOAT as u64, v]);
                next!()
            }
            slow!()
        });
        macro_rules! math { ($name:ident, $op:literal) => { #[no_mangle] pub static $name: [[Code; 4]; 8] = [
            d4!(op_math; 0, 0, $op), d4!(op_math; 0, 1, $op), d4!(op_math; 0, 2, $op), d4!(op_math; 0, 3, $op),
            d4!(op_math; 1, 0, $op), d4!(op_math; 1, 1, $op), d4!(op_math; 1, 2, $op), d4!(op_math; 1, 3, $op)]; }; }
        math!(kx_f_add, 0); math!(kx_f_sub, 1); math!(kx_f_mul, 2); math!(kx_f_and, 3); math!(kx_f_or, 4); math!(kx_f_xor, 5);
        piece!(op_add_int [A, D] |x, y, p, budget, vm, z| {
            let a = Term::load(place::<A>(x, y, n!(KX_N0)));
            if a[0] as u8 != kind::INT { slow!() }
            let Some(v) = (a[1] as i64).checked_add(n!(KX_N1) as i32 as i64) else { slow!() };
            put::<D>(place::<D>(x, y, n!(KX_N2)), [kind::INT as u64, v as u64]);
            next!()
        });
        #[no_mangle] pub static kx_f_add_int: [[Code; 4]; 2] = [d4!(op_add_int; 0), d4!(op_add_int; 1)];

        // ---- frames and calls

        // Small ones are cleared by whoever calls, one register at a time.
        piece!(op_allocate [CLEAR] |code; x, y, p, budget, vm, z| {
            let (p1, n) = (&mut *p, code.as_ptr().cast::<u64>().read() as usize);
            let base = p1.y_stack.len();
            if p1.y_stack.capacity() - base < n || !p1.push_frame_here(n) { slow!() }
            let start = p1.y_stack.as_mut_ptr().add(base);
            let (mut slot, end) = (start, start.add(n));
            while CLEAR == 1 && slot < end { clear(slot); slot = slot.add(1); }
            p1.y_stack.set_len(base + n);
            y = start;
            next!()
        });
        family!(kx_f_allocate, 2, [op_allocate::<0>, op_allocate::<1>]);
        /// Give the frame back. Its new Y registers.
        #[inline(always)]
        unsafe fn free_frame<const EMPTY: bool>(p: *mut Process) -> *mut Term {
            let p = &mut *p;
            let start = p.y_stack.as_mut_ptr();
            let (mut slot, end) = (start.add(p.cur_base), start.add(p.y_stack.len()));
            p.y_stack.set_len(p.cur_base);
            while !EMPTY && slot < end {
                if owns(slot) { release(Term::load(slot)); }
                slot = slot.add(1);
            }
            let f = p.frames.as_mut_ptr().add(p.frames.len() - 1);
            p.cp = (*f).saved_cp;
            (p.cur_base, p.cur_size) = ((*f).base, (*f).size as usize);
            if (*f).again > 0 { ((*f).base, (*f).again) = ((*f).base - (*f).size as usize, (*f).again - 1); } else { p.frames.set_len(p.frames.len() - 1); }
            start.add(p.cur_base)
        }
        piece!(op_deallocate [EMPTY] |x, y, p, budget, vm, z| { y = if EMPTY == 1 { free_frame::<true>(p) } else { free_frame::<false>(p) }; next!() });
        family!(kx_f_deallocate, 2, [op_deallocate::<0>, op_deallocate::<1>]);

        /// Go to an operation of a module: to its machine code, or back to the interpreter.
        macro_rules! go { ($op:expr, $mod:expr, $x:ident, $y:expr, $p:ident, $budget:expr, $vm:ident) => {{
            let (op, y, budget): (*const Op, _, u64) = ($op, $y, $budget);
            if (*op).code == Do::Native && budget != 0 { return std::mem::transmute::<usize, Code>((*op).native())(FREE, FREE, FREE, FREE, $x, y, $p, budget, $vm, 0); }
            (*$p).mod_id = $mod;
            (*$vm).jit.budget = budget;
            return op
        }}; }
        /// The machine code where a call returns to, from the start of the region, or 0.
        #[inline(always)]
        unsafe fn native(cp: Option<Return>) -> usize { (std::mem::transmute::<Option<Return>, u64>(cp) >> 42) as usize }
        piece!(op_return [LEAVE] |x, y, p, budget, vm, z| {
            // The last function of all has nowhere to return to, and code that was replaced has to be prepared again.
            let frames = &(*p).frames;
            if LEAVE == 0 && native((*p).cp) != 0 {
                let to = (*vm).jit.region + native((*p).cp);
                (*p).cp = None;
                return std::mem::transmute::<usize, Code>(to)(FREE, FREE, FREE, FREE, x, y, p, budget, vm, z)
            }
            if LEAVE > 0 && native((*frames.as_ptr().add(frames.len() - 1)).saved_cp) != 0 {
                y = if LEAVE == 2 { free_frame::<true>(p) } else { free_frame::<false>(p) };
                let to = (*vm).jit.region + native((*p).cp);
                (*p).cp = None;
                return std::mem::transmute::<usize, Code>(to)(FREE, FREE, FREE, FREE, x, y, p, budget, vm, z)
            }
            let cp = if LEAVE > 0 { &(*frames.as_ptr().add(frames.len() - 1)).saved_cp } else { &(*p).cp };
            let Some((m, pc)) = cp.map(Return::at) else { slow!() };
            let Some(c) = &(*(&(*vm).modules).as_ptr().add(m)).compact else { slow!() };
            if LEAVE > 0 { y = free_frame::<false>(p); }
            (*p).cp = None;
            go!((*c).op(pc), m, x, y, p, budget, vm)
        });
        family!(kx_f_return, 1, [op_return::<0>]);
        family!(kx_f_leave_return, 2, [op_return::<1>, op_return::<2>]);

        // [Y | X0] and return, for as long as it returns to this same place: the stack of a function such as map becomes
        // its list.
        piece!(op_put_lists [A] |x, y, p, budget, vm, z| {
            let (o, piece) = (this(z), &*(&(*vm).jit.pieces).as_ptr().add((z >> 48) as usize));
            let here = piece.base + *piece.at.as_ptr().add((o as *const Op as usize - piece.ops.as_ptr() as usize) / std::mem::size_of::<Op>()) as usize;
            loop {
                let from = at::<A>(x, y, o.a());
                let Some(words) = cell(Term::load(from), Term::load(x)) else { slow!() };
                let frames = &(*p).frames;
                let cp = (*frames.as_ptr().add(frames.len() - 1)).saved_cp;
                if native(cp) != 0 && budget > 1 {
                    take::<A>(from);
                    let l = make_cell(words);
                    Term::store(x, l);
                    y = free_frame::<false>(p);
                    let to = (*vm).jit.region + native(cp);
                    if to == here { budget -= 1; continue; }
                    (*p).cp = None;
                    return std::mem::transmute::<usize, Code>(to)(FREE, FREE, FREE, FREE, x, y, p, budget, vm, z)
                }
                let Some((m2, pc)) = cp.map(Return::at) else { slow!() };
                let Some(c) = &(*(&(*vm).modules).as_ptr().add(m2)).compact else { slow!() };
                take::<A>(from);
                let l = make_cell(words);
                Term::store(x, l);
                y = free_frame::<false>(p);
                let to = (*c).op(pc);
                if (*to).code != Do::Native || (*to).native() != here || budget < 2 {
                    (*p).cp = None;
                    go!(to, m2, x, y, p, budget, vm)
                }
                budget -= 1;
            }
        });
        family!(kx_f_put_lists, 4, [op_put_lists::<X>, op_put_lists::<Y>, op_put_lists::<XL>, op_put_lists::<YL>]);

        // Where a call returns to is already in the process, but for the interpreter it is not there yet: a BIF that fails
        // would show it twice.
        piece!(op_call [] |x, y, p, budget, vm, z| { go!(q!(KX_Q0) as *const Op, q!(KX_Q1) as usize, x, y, p, budget - 1, vm) });
        family!(kx_f_call, 1, [op_call]);
        // Before one that goes to machine code. With no reductions left, the interpreter does it all.
        piece!(op_count [] |x, y, p, budget, vm, z| {
            if budget == 1 { slow!() }
            budget -= 1;
            next!()
        });
        family!(kx_f_count, 1, [op_count]);
        piece!(op_call_late [HOW] |x, y, p, budget, vm, z| {
            let (o, m) = (this(z), module_of(vm, z));
            let to = o.known();
            if to.is_null() { if HOW == 0 { (*p).cp = None; } slow!() }
            let y = if HOW == 2 { free_frame::<false>(p) } else { y };
            go!(to, m, x, y, p, budget - 1, vm)
        });
        family!(kx_f_call_late, 3, [op_call_late::<0>, op_call_late::<1>, op_call_late::<2>]);
        // 0 is a call, 1 the last one of the function, 2 the same with a frame to give back and 3 when nothing is left in it.
        piece!(op_call_other [HOW] |code; x, y, p, budget, vm, z| {
            let o = this(z);
            let l = &*(*(&(*code.as_ptr().cast::<*const Compact>().read()).links).as_ptr().add(o.c as usize)).as_ptr();
            if l.version != (*vm).code_version || l.op.is_null() { if HOW == 0 { (*p).cp = None; } slow!() }
            let y = match HOW { 2 => free_frame::<false>(p), 3 => free_frame::<true>(p), _ => y };
            go!(l.op, l.module as usize, x, y, p, budget - 1, vm)
        });
        family!(kx_f_call_other, 4, [op_call_other::<0>, op_call_other::<1>, op_call_other::<2>, op_call_other::<3>]);
        // A loop. With no reductions left, the interpreter ends the turn at its start.
        piece!(op_again [] |x, y, p, budget, vm, z| {
            budget -= 1;
            if budget == 0 { slow!() }
            fail!()
        });
        family!(kx_f_again, 1, [op_again]);
        piece!(op_call_fun [A, HOW] |code; x, y, p, budget, vm, z| {
            macro_rules! leave { () => {{ if HOW == 0 { (*p).cp = None; } slow!() }}; }
            let o = this(z);
            let f = Term::load(at::<A>(x, y, o.a()));
            let l = &*(*(&(*code.as_ptr().cast::<*const Compact>().read()).links).as_ptr().add(o.c as usize)).as_ptr();
            if f[0] as u8 != kind::FUN || l.version != (*vm).code_version { leave!() }
            let Term::Fun(fun) = &*(&raw const f as *const Term) else { leave!() };
            let FunVal::Local { code, entry_label, arity, env, .. } = &**fun else { leave!() };
            if *arity != o.n as usize || env.len() > 8 { leave!() }
            let code = *code;
            // Nearly always the one that this place called before.
            let to = if l.module == code as u32 && l.label == *entry_label as u32 && l.label != 0 { l.op } else {
                let m = &*(&(*vm).modules).as_ptr().add(code);
                let Some(c) = &m.compact else { leave!() };
                let pc = *m.labels.as_ptr().add(*entry_label);
                if pc & LATER != 0 || c.pieces.len() != m.code.len() { leave!() }
                (**c).op(pc as usize)
            };
            if !env.is_empty() {
                // What it has inside goes after the arguments, maybe over the fun.
                let (mut from, n) = (env.as_ptr(), env.len());
                let mut to = x.add(*arity);
                *(f[1] as *mut u32) += 1;
                let end = from.add(n);
                while from < end {
                    let v = Term::load(from);
                    if v[0] as u8 >= kind::CONS { retain(v); }
                    put::<X>(to, v);
                    (from, to) = (from.add(1), to.add(1));
                }
                release(f);
            }
            let y = match HOW { 2 => free_frame::<false>(p), 3 => free_frame::<true>(p), _ => y };
            go!(to, code, x, y, p, budget - 1, vm)
        });
        family!(kx_f_call_fun, 8, [op_call_fun::<0, 0>, op_call_fun::<0, 1>, op_call_fun::<0, 2>, op_call_fun::<0, 3>, op_call_fun::<1, 0>, op_call_fun::<1, 1>, op_call_fun::<1, 2>, op_call_fun::<1, 3>]);

        /// The binary that a match goes through.
        macro_rules! bin { ($at:expr) => {{ let Term::MatchCtx(c) = &*$at else { slow!() }; &mut *c.as_ptr() }}; }
        piece!(op_bin_int [A, BYTE, D] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            let bits = if BYTE == 1 { 8 } else { n!(KX_N1) };
            if c.bin.bit_len() - c.bit_pos < bits { fail!() }
            let start = c.bin.bit_offset() + c.bit_pos;
            if start % 8 != 0 { slow!() }
            let from = c.bin.bytes().as_ptr().add(start / 8);
            let mut v = *from as u64;
            if BYTE == 0 {
                let mut i = 1;
                while i < n!(KX_N3) { v = v << 8 | *from.add(i) as u64; asm!("", options(nomem, nostack, preserves_flags)); i += 1; }
            }
            c.bit_pos += bits;
            put::<D>(place::<D>(x, y, n!(KX_N2)), [kind::INT as u64, v]);
            next!()
        });
        // Any number of bits, from any place.
        piece!(op_bin_bits [A, D] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            let bits = n!(KX_N1);
            if c.bin.bit_len() - c.bit_pos < bits { fail!() }
            let start = c.bin.bit_offset() + c.bit_pos;
            let end = start + bits - 1;
            let bytes = c.bin.bytes().as_ptr();
            let (mut from, last) = (bytes.add(start / 8), bytes.add(end / 8));
            let mut v = *from as u64;
            while from < last { from = from.add(1); v = v << 8 | *from as u64; asm!("", options(nomem, nostack, preserves_flags)); }
            c.bit_pos += bits;
            put::<D>(place::<D>(x, y, n!(KX_N2)), [kind::INT as u64, v >> (7 - end % 8) & u64::MAX >> (n!(KX_N3) & 63)]);
            next!()
        });
        #[no_mangle] pub static kx_f_bin_bits: [[Code; 4]; 2] = [d4!(op_bin_bits; 0), d4!(op_bin_bits; 1)];
        // One of the first 128.
        piece!(op_bin_utf8 [A, D] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            let start = c.bin.bit_offset() + c.bit_pos;
            if c.bin.bit_len() - c.bit_pos < 8 || start % 8 != 0 { slow!() }
            let v = *c.bin.bytes().as_ptr().add(start / 8);
            if v > 127 { slow!() }
            c.bit_pos += 8;
            put::<D>(place::<D>(x, y, n!(KX_N2)), [kind::INT as u64, v as u64]);
            next!()
        });
        #[no_mangle] pub static kx_f_bin_utf8: [[Code; 4]; 2] = [d4!(op_bin_utf8; 0), d4!(op_bin_utf8; 1)];
        #[no_mangle] pub static kx_f_bin_byte: [[Code; 4]; 2] = [d4!(op_bin_int; 0, 1), d4!(op_bin_int; 1, 1)];
        #[no_mangle] pub static kx_f_bin_int: [[Code; 4]; 2] = [d4!(op_bin_int; 0, 0), d4!(op_bin_int; 1, 0)];
        piece!(op_bin_skip [A] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            if c.bin.bit_len() - c.bit_pos < n!(KX_N1) { fail!() }
            c.bit_pos += n!(KX_N1);
            next!()
        });
        family!(kx_f_bin_skip, 2, [op_bin_skip::<0>, op_bin_skip::<1>]);
        piece!(op_bin_need [A] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            let left = c.bin.bit_len() - c.bit_pos;
            test!(left >= n!(KX_N1) && (left - n!(KX_N1)) & n!(KX_N2) == 0)
        });
        family!(kx_f_bin_need, 2, [op_bin_need::<0>, op_bin_need::<1>]);
        piece!(op_bin_end [A] |x, y, p, budget, vm, z| {
            let c = bin!(place::<A>(x, y, n!(KX_N0)));
            test!(c.bin.bit_len() - c.bit_pos == n!(KX_N1))
        });
        family!(kx_f_bin_end, 2, [op_bin_end::<0>, op_bin_end::<1>]);
        piece!(op_bin_position [A, D] |x, y, p, budget, vm, z| {
            let at = bin!(place::<A>(x, y, n!(KX_N0))).bit_pos;
            put::<D>(place::<D>(x, y, n!(KX_N2)), [kind::INT as u64, at as u64]);
            next!()
        });
        #[no_mangle] pub static kx_f_bin_position: [[Code; 4]; 2] = [d4!(op_bin_position; 0), d4!(op_bin_position; 1)];
        piece!(op_bin_seek [A, B] |x, y, p, budget, vm, z| {
            let to = Term::load(place::<B>(x, y, n!(KX_N1)));
            if to[0] as u8 != kind::INT { slow!() }
            bin!(place::<A>(x, y, n!(KX_N0))).bit_pos = to[1] as usize;
            next!()
        });
        family!(kx_f_bin_seek, 4, [op_bin_seek::<0, 0>, op_bin_seek::<0, 1>, op_bin_seek::<1, 0>, op_bin_seek::<1, 1>]);

        /// What the VM has a function for.
        piece!(op_help [TEST] |x, y, p, budget, vm, z| {
            // What was started before goes on.
            if TEST == 2 && *(at::<X>(x, y, this(z).a()) as *const u8) == kind::MATCH { next!() }
            if TEST == 3 && *(at::<Y>(x, y, this(z).a()) as *const u8) == kind::MATCH { next!() }
            let how = std::mem::transmute::<u64, Help>(q!(KX_Q0))(vm, this(z), module_of(vm, z));
            // The last call of a function gave its frame back.
            if TEST == 4 { y = (*p).y_stack.as_mut_ptr().add((*p).cur_base); }
            if how == 0 { next!() }
            if TEST > 0 && TEST < 4 && how == 1 { fail!() }
            slow!()
        });
        family!(kx_f_help, 5, [op_help::<0>, op_help::<1>, op_help::<2>, op_help::<3>, op_help::<4>]);

        // ---- shared by all: back to the interpreter

        piece!(op_leave [] |x, y, p, budget, vm, z| { (*vm).jit.budget = budget; z as *const Op });
        family!(kx_f_leave, 1, [op_leave]);
        piece!(op_one [] |x, y, p, budget, vm, z| {
            let to = kx_one(vm, z, budget);
            let j = &(*vm).jit;
            return to(FREE, FREE, FREE, FREE, x, j.y, p, j.budget, vm, j.at as u64);
        });
        family!(kx_f_one, 1, [op_one]);
        piece!(op_out [] |x, y, p, budget, vm, z| {
            (*p).mod_id = (*(&(*vm).jit.pieces).as_ptr().add((z >> 48) as usize)).mod_id;
            (*vm).jit.budget = budget;
            (z << 16 >> 16) as *const Op
        });
        family!(kx_f_out, 1, [op_out]);
    }
}


struct BitWriter {
    bytes: Vec<u8>,
    bit_len: usize,
}

impl BitWriter {
    fn push_bit(&mut self, bit: bool) { self.push_bits(bit as u64, 1); }

    /// The last `n` bits of a number, up to 64.
    #[inline(always)]
    fn push_bits(&mut self, v: u64, n: usize) {
        if n == 0 { return; }
        let used = self.bit_len % 8;
        self.bit_len += n;
        self.bytes.reserve(16);
        // SAFETY: there is room for all that is written, and what counts of it has a value.
        unsafe {
            let len = self.bytes.len() - (used > 0) as usize;
            let to = self.bytes.as_mut_ptr().add(len);
            if used + n <= 64 {
                let before = if used > 0 { (*to as u64 >> (8 - used)) << (n - 1) << 1 } else { 0 };
                std::ptr::write_unaligned(to as *mut [u8; 8], ((before | v & u64::MAX >> (64 - n)) << (64 - used - n)).to_be_bytes());
            } else {
                let before = (*to as u128 >> (8 - used)) << n;
                std::ptr::write_unaligned(to as *mut [u8; 16], ((before | (v & u64::MAX >> (64 - n)) as u128) << (128 - used - n)).to_be_bytes());
            }
            self.bytes.set_len(len + (used + n).div_ceil(8));
        }
    }

    fn push_bytes(&mut self, slice: &[u8]) {
        if self.bit_len % 8 == 0 {
            self.bytes.extend_from_slice(slice);
            self.bit_len += slice.len() * 8;
        } else {
            let mut eight = slice.chunks_exact(8);
            for b in eight.by_ref() { self.push_bits(u64::from_be_bytes(b.try_into().unwrap()), 64); }
            for b in eight.remainder() { self.push_bits(*b as u64, 8); }
        }
    }

    fn push_bin(&mut self, bin: &BinVal, nbits: usize) {
        let (mut at, mut left) = (bin.bit_offset(), nbits);
        if at % 8 == 0 {
            self.push_bytes(&bin.bytes()[at / 8..][..left / 8]);
            at += left / 8 * 8;
            left %= 8;
        }
        while left > 0 {
            // They are in 8 bytes, wherever they start.
            let n = left.min(56);
            let from = &bin.bytes()[at / 8..=(at + n - 1) / 8];
            let v = from.iter().fold(0, |v, b| v << 8 | *b as u64);
            self.push_bits(v >> (7 - (at + n - 1) % 8), n);
            at += n;
            left -= n;
        }
    }

    fn push_int(&mut self, bi: &BigInt, nbits: usize, little: bool) {
        if nbits == 0 { return; }
        // The low bits, in two's complement.
        let low = bi.bits(&BigInt::from_i128(1).shl(nbits).sub(&BigInt::from_i128(1)), |x, y| x & y);
        if little && nbits % 8 != 0 { return (0..nbits).for_each(|i| self.push_bit(low.get_bit(bit_place(i, nbits, little)))); }
        let mut bytes = low.to_le_bytes();
        bytes.resize(nbits.div_ceil(8), 0);
        if !little { bytes.reverse(); }
        let first = if nbits % 8 == 0 { 8 } else { nbits as u32 % 8 };
        self.push_bits(bytes[0] as u64, first as _);
        for b in &bytes[1..] { self.push_bits(*b as u64, 8); }
    }
}

/// The weight of the bit at `i`. In little endian, what is left of a size that is not a number of bytes goes
/// in the last byte.
fn bit_place(i: usize, nbits: usize, little: bool) -> usize {
    if little { i / 8 * 8 + (nbits - i / 8 * 8).min(8) - 1 - i % 8 } else { nbits - 1 - i }
}

fn bs_read_int(bin: &BinVal, bit_pos: usize, nbits: usize, little: bool, signed: bool) -> Option<Term> {
    if nbits == 0 { return Some(Term::Int(0)); }
    if nbits <= 64 && (!little || nbits % 8 == 0) {
        let start = bin.bit_offset() + bit_pos;
        let (first, last) = (start / 8, (start + nbits - 1) / 8);
        let wide = bin.bytes()[first..=last].iter().fold(0u128, |n, b| n << 8 | *b as u128);
        let mut n = (wide >> (7 - (start + nbits - 1) % 8)) as u64 & (u64::MAX >> (64 - nbits));
        if little { n = n.swap_bytes() >> (64 - nbits); }
        if signed && n >> (nbits - 1) & 1 != 0 { return Some(Term::Int((n | !(u64::MAX >> (64 - nbits))) as i64)); }
        return Some(Term::int(n as i128));
    }
    if nbits > BigInt::MOST { return None; }
    let mut n = if little && nbits % 8 != 0 {
        let mut n = BigInt::zero();
        for i in 0..nbits { if bin.get_bit(bit_pos + i) { n.set_bit(bit_place(i, nbits, little)); } }
        n
    } else {
        let part = bin.part(bit_pos, nbits);
        if little { BigInt::from_le_unsigned(false, &part.aligned()) } else { BigInt::from_be_unsigned(&part.aligned()).shr_trunc((8 - nbits % 8) % 8) }
    };
    n.norm();
    if signed && n.bit_len() == nbits { n = n.sub(&BigInt::from_i128(1).shl(nbits)); }
    Some(Term::from_bigint(n))
}

fn bs_read_float(bin: &BinVal, bit_pos: usize, nbits: usize, little: bool) -> Option<Term> {
    if !matches!(nbits, 16 | 32 | 64) { return None; }
    let bits = (0..nbits).fold(0u64, |v, i| v << 1 | bin.get_bit(bit_pos + i) as u64) << (64 - nbits);
    let bits = if little { bits.swap_bytes() } else { bits >> (64 - nbits) };
    let f = match nbits {
        16 => f16_value(bits as u16),
        32 => f32::from_bits(bits as u32) as f64,
        _ => f64::from_bits(bits),
    };
    f.is_finite().then_some(Term::Float(f))
}

/// A float of 16 bits: 1 of sign, 5 of exponent, 10 of fraction.
fn f16_value(h: u16) -> f64 {
    let (e, m) = ((h >> 10 & 31) as i32, (h & 1023) as f64);
    let v = match e {
        0 => m * 2f64.powi(-24),
        31 => f64::INFINITY,
        _ => (1024.0 + m) * 2f64.powi(e - 25),
    };
    if h >> 15 == 1 { -v } else { v }
}

/// The nearest one, and of two as near the even one
fn f16_bits(f: f64) -> u16 {
    let a = f.abs();
    let e = if a < 2f64.powi(-14) { 1 } else { (((a.to_bits() >> 52) as i32) - 1023 + 15).min(31) };
    // The carry of the fraction into the exponent is right.
    let m = (a * 2f64.powi(25 - e)).round_ties_even();
    let h = if a >= 65520.0 { 0x7c00 } else { ((e - 1) << 10) as u16 + m as u16 };
    h | if f.is_sign_negative() { 0x8000 } else { 0 }
}

fn bs_read_byte(b: &BinMatchCtx, byte_off: usize) -> Option<u8> {
    let bp = b.bit_pos + byte_off * 8;
    if bp + 8 > b.bin.bit_len() { return None; }
    let mut v = 0u8;
    for k in 0..8 {
        if b.bin.get_bit(bp + k) { v |= 1 << (7 - k); }
    }
    Some(v)
}

fn bs_read_utf8(b: &mut BinMatchCtx) -> Option<u32> {
    let b0 = bs_read_byte(b, 0)?;
    let (len, mut cp) = if b0 < 0x80 {
        (1, b0 as u32)
    } else if b0 & 0xE0 == 0xC0 {
        (2, (b0 & 0x1F) as u32)
    } else if b0 & 0xF0 == 0xE0 {
        (3, (b0 & 0x0F) as u32)
    } else if b0 & 0xF8 == 0xF0 {
        (4, (b0 & 0x07) as u32)
    } else {
        return None;
    };
    for i in 1..len {
        let bx = bs_read_byte(b, i)?;
        if bx & 0xC0 != 0x80 { return None; }
        cp = (cp << 6) | ((bx & 0x3F) as u32);
    }
    let _ = char::from_u32(cp)?;
    b.bit_pos += len * 8;
    Some(cp)
}

fn bs_read_utf16(b: &mut BinMatchCtx, little: bool) -> Option<u32> {
    let a0 = bs_read_byte(b, 0)?;
    let a1 = bs_read_byte(b, 1)?;
    let u0 = if little { u16::from_le_bytes([a0, a1]) } else { u16::from_be_bytes([a0, a1]) };
    if (0xD800..=0xDBFF).contains(&u0) {
        let a2 = bs_read_byte(b, 2)?;
        let a3 = bs_read_byte(b, 3)?;
        let u1 = if little { u16::from_le_bytes([a2, a3]) } else { u16::from_be_bytes([a2, a3]) };
        if !(0xDC00..=0xDFFF).contains(&u1) { return None; }
        let cp = 0x10000 + (((u0 as u32 - 0xD800) << 10) | (u1 as u32 - 0xDC00));
        b.bit_pos += 32;
        Some(cp)
    } else {
        let _ = char::from_u32(u0 as u32)?;
        b.bit_pos += 16;
        Some(u0 as u32)
    }
}

fn bs_read_utf32(b: &mut BinMatchCtx, little: bool) -> Option<u32> {
    let mut arr = [0u8; 4];
    for i in 0..4 { arr[i] = bs_read_byte(b, i)?; }
    let cp = if little { u32::from_le_bytes(arr) } else { u32::from_be_bytes(arr) };
    let _ = char::from_u32(cp)?;
    b.bit_pos += 32;
    Some(cp)
}

// ============================================================================
// 8. Programs of an Erlang installation, chosen by the name of the executable
// ============================================================================

const ERTS: &str = "erts-17.1.4";

fn main() {
    // Before there is another thread: some of the calls of a plan ask for that.
    if env::args_os().next().is_some_and(|a| a == port_program::PLAN) { port_program::run_plan(); }
    {
        let argv: Vec<String> = env::args_os().map(|a| a.to_string_lossy().into_owned()).collect();
        let prog = argv.first().map(|s| s.rsplit('/').next().unwrap_or("")).unwrap_or("");
        let vfs_mount = if argv.get(1).is_some_and(|a| a == "--vfs-mount") && argv.len() == 4 {
            Some((argv[2].as_str(), argv[3].as_str()))
        } else if prog == "kylix" && argv.get(1).is_some_and(|a| a == "vfs") && argv.get(2).is_some_and(|a| a == "mount") && argv.len() == 5 {
            Some((argv[3].as_str(), argv[4].as_str()))
        } else {
            None
        };
        if let Some((kvfs, mnt)) = vfs_mount {
            if let Err(e) = bundle::mount_fuse(kvfs, mnt) {
                eprintln!("kylix vfs mount: {e}");
                std::process::exit(1);
            }
            return;
        }
    }
    let vm = std::thread::spawn(start);
    // Signals interrupt the wait of the VM, not this one.
    signals::block();
    if vm.join().is_err() { std::process::exit(101); }
}

fn start() {
    let built = bundle::Footer::read().map(|f| f.target);
    let mut args = env::args_os().map(|a| a.to_string_lossy().into_owned());
    let program = args.next().unwrap_or_default();
    match program.rsplit('/').next().unwrap() {
        // These have little to keep, and need no pools.
        "epmd" => return epmd::main(&args.collect::<Vec<_>>()),
        name @ ("memsup" | "cpu_sup") => return port_program::run_helper(name),
        // The two processes of a fork cannot have the same pools: it is before them.
        _ if built.is_some() => {}
        _ => if args.take_while(|a| a != "-extra").any(|a| a == "-detached") && !detach() { return; }
    }
    drop(program);
    memory::init(built);
    // Terms can be nested as deep as memory allows, and the code that goes through them is recursive.
    memory::with_stack(run);
}

static DETACHED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Continue in a background process. False in the one that must end.
fn detach() -> bool {
    use std::{ffi::c_int, os::fd::AsRawFd};
    extern "C" { fn fork() -> c_int; fn setsid() -> c_int; fn dup2(from: c_int, to: c_int) -> c_int; }
    // SAFETY: the descriptors are valid, and this is the only thread that does something.
    unsafe {
        if fork() != 0 { return false; }
        setsid();
        if let Ok(null) = fs::OpenOptions::new().read(true).write(true).open("/dev/null") {
            for fd in 0..3 { dup2(null.as_raw_fd(), fd); }
        }
    }
    DETACHED.store(true, std::sync::atomic::Ordering::Relaxed);
    true
}

extern "C" fn run() {
    // A panic can not go on to the other stack.
    if std::panic::catch_unwind(run_program).is_err() { std::process::exit(101); }
}

fn run_program() {
    list::init();
    let mut args: Vec<String> = env::args_os().map(|a| a.to_string_lossy().into_owned()).collect();
    let program = args.remove(0);
    if bundle::Footer::read().is_some() {
        let own = bundle::read(bundle::ARGS).unwrap_or_else(|e| { eprintln!("{program}: the files of the program are not valid: {e}"); std::process::exit(1) });
        let own = String::from_utf8_lossy(&own).lines().map(String::from).collect::<Vec<_>>();
        return run_erl(&program, "bundle", own.into_iter().chain(args).collect());
    }
    let name = program.rsplit('/').next().unwrap();
    let flags = |list: &[&str], rest: Vec<String>| list.iter().map(|s| s.to_string()).chain(rest).collect();
    let args = match name {
        "erlc" => {
            // Code paths are for the emulator, the rest for erl_compile.
            let (mut paths, mut rest) = (vec![], vec![]);
            let mut it = args.into_iter();
            while let Some(a) = it.next() {
                if a == "-pa" || a == "-pz" { paths.push(a); paths.extend(it.next()); } else { rest.push(a); }
            }
            paths.extend(["-s", "erl_compile", "compile_cmdline", "-extra"].map(String::from));
            paths.append(&mut rest);
            flags(&["-noinput", "-mode", "minimal", "-boot", "start_clean"], paths)
        }
        "escript" => escript_args(args),
        // The MCP server is the only command that reads its input.
        "kylix" => flags(&[if args.starts_with(&["semantic".into(), "mcp".into()]) { "-noshell" } else { "-noinput" }, "-boot", "no_dot_erlang", "-s", "kylix_build", "main", "-extra"], args),
        "dialyzer" => flags(&["+B", "-noinput", "-boot", "start_clean", "-run", "dialyzer", "plain_cl", "-extra"], args),
        "typer" => flags(&["+B", "-noinput", "-boot", "start_clean", "-run", "typer", "start", "-extra"], args),
        "kylix_vm" => match args.iter().position(|a| a == "-main") {
            _ if args.iter().take_while(|a| *a != "-main").any(|a| a == "--version") => return println!("Kylix VM 1.0.5 (Rust BEAM OTP 29)"),
            Some(at) => {
                let rest = args.split_off(at + 1);
                args.pop();
                args.extend(["-noshell", "-boot", "no_dot_erlang", "-s", "kylix_boot", "main", "-extra"].map(String::from));
                args.extend(rest);
                args
            }
            None => args,
        },
        _ => args,
    };
    run_erl(&program, name, args);
}

/// A program made by `kylix build`: this executable with the files of the program after it. They are
/// the ones that Erlang code finds in the folder ROOT, and are only read.
/// Virtual filesystem embedded in a standalone executable (`KYLIXFS1`, with `KYLIXBN1` fallback).
///
/// `KYLIXFS1` is mapped read-only via `mmap(PROT_READ, MAP_PRIVATE)` directly from `/proc/self/exe`:
///   - Zero heap allocation for the index at startup (inodes, dir entries and strings stay in mmap).
///   - O(log K) binary search per path component and O(K) direct `list_dir`.
///   - Per-file storage: RAW (zero-copy from mmap), ZLIB (single stream <= 64 KiB), or ZLIB_BLOCKS
///     (64 KiB blocks decompressed on demand for `pread`/`seek`).
pub mod bundle {
    use crate::kylix_bif::zlib_nif::uncompress;
    use std::{collections::BTreeMap, fs::File, io, os::fd::AsRawFd, os::unix::fs::FileExt, ptr::null_mut, sync::OnceLock};

    extern "C" {
        fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    }

    pub const ROOT: &str = "/@kylix";
    /// The arguments of the VM, one in each line.
    pub const ARGS: &str = "args";
    const MAGIC_V1: &[u8; 8] = b"KYLIXBN1";
    const MAGIC_V2: &[u8; 8] = b"KYLIXFS1";
    const RAW_FLAG: u32 = 0x8000_0000;

    /// An open file in `prim_file`: either an OS file descriptor or a lazy VFS handle (no memfd).
    pub enum OpenFile {
        Os(File),
        Vfs(VfsHandle),
    }

    pub struct VfsHandle {
        pub inode: u32,
        pub raw_size: u64,
        pub pos: u64,
        /// Cached decompressed block `(block_index, data)` for sequential reads on compressed files.
        cached: Option<(u32, Vec<u8>)>,
        /// Fallback for legacy KYLIXBN1 bundles.
        legacy: Option<Vec<u8>>,
    }

    enum FooterKind {
        V1 { index: u64, size: u64 },
        V2 { image_size: u64, file_len: u64 },
    }

    pub struct Footer { exe: File, kind: FooterKind, pub target: u64 }
    impl Footer {
        pub fn read() -> Option<Footer> {
            let exe = File::open("/proc/self/exe").ok()?;
            let file_len = exe.metadata().ok()?.len();
            let u64_le = |b: &[u8], i: usize| u64::from_le_bytes(b[i..i + 8].try_into().unwrap());
            // Check KYLIXFS1 (64-byte footer) first.
            if file_len >= 80 {
                let mut b = [0u8; 64];
                if exe.read_exact_at(&mut b, file_len - 64).is_ok() && b[56..64] == *MAGIC_V2 {
                    let image_size = u64_le(&b, 0);
                    let target = u64_le(&b, 48);
                    if image_size >= 80 && image_size <= file_len {
                        return Some(Footer { exe, kind: FooterKind::V2 { image_size, file_len }, target });
                    }
                }
            }
            // Fallback to legacy KYLIXBN1 (32-byte footer).
            if file_len >= 32 {
                let mut b = [0u8; 32];
                if exe.read_exact_at(&mut b, file_len - 32).is_ok() && b[24..32] == *MAGIC_V1 {
                    return Some(Footer { exe, kind: FooterKind::V1 { index: u64_le(&b, 0), size: u64_le(&b, 8) }, target: u64_le(&b, 16) });
                }
            }
            None
        }
    }

    struct VfsImage {
        _exe: File,
        data: &'static [u8],
        block_size: usize,
        inode_off: usize,
        inode_count: u32,
        dir_off: usize,
        dir_count: u32,
        str_off: usize,
        str_size: usize,
    }

    #[derive(Clone, Copy)]
    struct Inode {
        kind: u8,
        comp: u8,
        data_off: usize,
        stored_size: usize,
        raw_size: usize,
    }

    enum Bundle {
        V2(VfsImage),
        V1 { exe: File, files: BTreeMap<String, (u64, usize, usize)> },
    }

    static BUNDLE: OnceLock<Option<Bundle>> = OnceLock::new();

    fn u16_le(b: &[u8], i: usize) -> u16 { u16::from_le_bytes(b[i..i + 2].try_into().unwrap()) }
    fn u32_le(b: &[u8], i: usize) -> u32 { u32::from_le_bytes(b[i..i + 4].try_into().unwrap()) }
    fn u64_le(b: &[u8], i: usize) -> u64 { u64::from_le_bytes(b[i..i + 8].try_into().unwrap()) }

    impl VfsImage {
        fn open(exe: File, image_size: u64, file_len: u64) -> Option<VfsImage> {
            let base = file_len.checked_sub(image_size)?;
            let map_off = base & !4095u64;
            let delta = (base - map_off) as usize;
            let img_len = usize::try_from(image_size).ok()?;
            let map_len = delta.checked_add(img_len)?;
            let ptr = unsafe { mmap(null_mut(), map_len, 1, 2, exe.as_raw_fd(), map_off as i64) };
            if ptr == (-1isize as *mut u8) || ptr.is_null() { return None; }
            let data: &'static [u8] = unsafe { std::slice::from_raw_parts(ptr.add(delta), img_len) };
            if data.len() < 80 || &data[0..8] != MAGIC_V2 || u32_le(data, 8) != 1 { return None; }
            let block_size = u32_le(data, 12) as usize;
            if block_size == 0 { return None; }
            let f = &data[data.len() - 64..];
            let inode_off = usize::try_from(u64_le(f, 8)).ok()?;
            let inode_count = u32_le(f, 16);
            let dir_count = u32_le(f, 20);
            let dir_off = usize::try_from(u64_le(f, 24)).ok()?;
            let str_off = usize::try_from(u64_le(f, 32)).ok()?;
            let str_size = usize::try_from(u64_le(f, 40)).ok()?;
            if inode_off.checked_add(inode_count as usize * 32)? > data.len() - 64 { return None; }
            if dir_off.checked_add(dir_count as usize * 12)? > data.len() - 64 { return None; }
            if str_off.checked_add(str_size)? > data.len() - 64 { return None; }
            Some(VfsImage { _exe: exe, data, block_size, inode_off, inode_count, dir_off, dir_count, str_off, str_size })
        }

        fn inode(&self, id: u32) -> Option<Inode> {
            if id >= self.inode_count { return None; }
            let o = self.inode_off + id as usize * 32;
            Some(Inode {
                kind: self.data[o],
                comp: self.data[o + 1],
                data_off: u64_le(self.data, o + 8) as usize,
                stored_size: u64_le(self.data, o + 16) as usize,
                raw_size: u64_le(self.data, o + 24) as usize,
            })
        }

        fn dir_entry(&self, idx: usize) -> Option<(&'static [u8], u32)> {
            if idx >= self.dir_count as usize { return None; }
            let o = self.dir_off + idx * 12;
            let name_off = u32_le(self.data, o) as usize;
            let name_len = u16_le(self.data, o + 4) as usize;
            let child = u32_le(self.data, o + 8);
            let end = name_off.checked_add(name_len)?;
            if end > self.str_size { return None; }
            Some((&self.data[self.str_off + name_off..self.str_off + end], child))
        }

        fn lookup(&self, path: &str) -> io::Result<(u32, Inode)> {
            let mut cur = 0u32;
            let mut inode = self.inode(0).ok_or_else(missing)?;
            if path.is_empty() { return Ok((cur, inode)); }
            for seg in path.split('/') {
                if seg.is_empty() { continue; }
                if inode.kind != 1 { return Err(io::Error::from_raw_os_error(20)); }
                let first = inode.data_off;
                let count = inode.stored_size;
                let target = seg.as_bytes();
                let (mut lo, mut hi) = (0usize, count);
                let mut found = None;
                while lo < hi {
                    let mid = lo + ((hi - lo) >> 1);
                    let (name, child) = self.dir_entry(first + mid).ok_or(io::ErrorKind::InvalidData)?;
                    match name.cmp(target) {
                        std::cmp::Ordering::Equal => { found = Some(child); break; }
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                    }
                }
                cur = found.ok_or_else(missing)?;
                inode = self.inode(cur).ok_or(io::ErrorKind::InvalidData)?;
            }
            Ok((cur, inode))
        }

        fn read_block(&self, inode: Inode, block_idx: u32) -> io::Result<Vec<u8>> {
            let t_off = inode.data_off + (block_idx as usize) * 8;
            if t_off + 8 > self.data.len() { return Err(io::ErrorKind::InvalidData.into()); }
            let rel_off = u32_le(self.data, t_off) as usize;
            let size_field = u32_le(self.data, t_off + 4);
            let is_raw = (size_field & RAW_FLAG) != 0;
            let len = (size_field & !RAW_FLAG) as usize;
            let start = inode.data_off.checked_add(rel_off).ok_or(io::ErrorKind::InvalidData)?;
            let end = start.checked_add(len).ok_or(io::ErrorKind::InvalidData)?;
            if end > self.data.len() { return Err(io::ErrorKind::InvalidData.into()); }
            let slice = &self.data[start..end];
            if is_raw {
                Ok(slice.to_vec())
            } else {
                uncompress(slice, self.block_size).map(|d| d.0).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
            }
        }

        fn read_all(&self, inode: Inode) -> io::Result<Vec<u8>> {
            if inode.raw_size == 0 { return Ok(Vec::new()); }
            let end = inode.data_off.checked_add(inode.stored_size).ok_or(io::ErrorKind::InvalidData)?;
            if end > self.data.len() { return Err(io::ErrorKind::InvalidData.into()); }
            match inode.comp {
                0 => Ok(self.data[inode.data_off..end].to_vec()),
                1 => uncompress(&self.data[inode.data_off..end], inode.raw_size).map(|d| d.0)
                    .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e)),
                2 => {
                    let num_blocks = inode.raw_size.div_ceil(self.block_size);
                    let mut out = Vec::with_capacity(inode.raw_size);
                    for b in 0..num_blocks {
                        out.extend_from_slice(&self.read_block(inode, b as u32)?);
                    }
                    Ok(out)
                }
                _ => Err(io::ErrorKind::InvalidData.into()),
            }
        }

        fn read_range(&self, inode: Inode, offset: u64, len: usize, cached: &mut Option<(u32, Vec<u8>)>) -> io::Result<Vec<u8>> {
            if offset >= inode.raw_size as u64 || len == 0 { return Ok(Vec::new()); }
            let start = offset as usize;
            let avail = (inode.raw_size - start).min(len);
            match inode.comp {
                0 => {
                    let s = inode.data_off + start;
                    Ok(self.data[s..s + avail].to_vec())
                }
                1 => {
                    let data = match cached {
                        Some((0, buf)) => buf.as_slice(),
                        _ => {
                            let all = self.read_all(inode)?;
                            *cached = Some((0, all));
                            cached.as_ref().unwrap().1.as_slice()
                        }
                    };
                    Ok(data[start..start + avail].to_vec())
                }
                2 => {
                    let mut out = Vec::with_capacity(avail);
                    let mut cur = start;
                    let target_end = start + avail;
                    while cur < target_end {
                        let blk = (cur / self.block_size) as u32;
                        let in_blk = cur % self.block_size;
                        let need = (target_end - cur).min(self.block_size - in_blk);
                        let data = match cached {
                            Some((b, buf)) if *b == blk => buf.as_slice(),
                            _ => {
                                let buf = self.read_block(inode, blk)?;
                                *cached = Some((blk, buf));
                                cached.as_ref().unwrap().1.as_slice()
                            }
                        };
                        let take = need.min(data.len().saturating_sub(in_blk));
                        out.extend_from_slice(&data[in_blk..in_blk + take]);
                        cur += take;
                        if take == 0 { break; }
                    }
                    Ok(out)
                }
                _ => Err(io::ErrorKind::InvalidData.into()),
            }
        }

        fn list_dir(&self, inode: Inode) -> io::Result<Vec<String>> {
            if inode.kind != 1 { return Err(io::Error::from_raw_os_error(20)); }
            let mut out = Vec::with_capacity(inode.stored_size);
            for i in 0..inode.stored_size {
                let (name, _) = self.dir_entry(inode.data_off + i).ok_or(io::ErrorKind::InvalidData)?;
                let s = std::str::from_utf8(name).map_err(|_| io::ErrorKind::InvalidData)?;
                out.push(s.to_string());
            }
            Ok(out)
        }
    }

    fn open() -> Option<Bundle> {
        let Footer { exe, kind, .. } = Footer::read()?;
        match kind {
            FooterKind::V2 { image_size, file_len } => Some(Bundle::V2(VfsImage::open(exe, image_size, file_len)?)),
            FooterKind::V1 { index, size } => {
                let index = part(&exe, index, size as usize).ok()?;
                let (mut files, mut at) = (BTreeMap::new(), &index[..]);
                fn take<'a>(at: &mut &'a [u8], n: usize) -> Option<&'a [u8]> { let (a, b) = at.split_at_checked(n)?; *at = b; Some(a) }
                while !at.is_empty() {
                    let n = u16::from_le_bytes(take(&mut at, 2)?.try_into().ok()?) as usize;
                    let name = String::from_utf8(take(&mut at, n)?.to_vec()).ok()?;
                    let place = u64::from_le_bytes(take(&mut at, 8)?.try_into().ok()?);
                    let mut size = || Some(u32::from_le_bytes(take(&mut at, 4)?.try_into().ok()?) as usize);
                    files.insert(name, (place, size()?, size()?));
                }
                Some(Bundle::V1 { exe, files })
            }
        }
    }

    fn part(exe: &File, at: u64, size: usize) -> io::Result<Vec<u8>> {
        if size as u64 > exe.metadata()?.len() { return Err(io::ErrorKind::InvalidData.into()); }
        let mut data = vec![0; size];
        exe.read_exact_at(&mut data, at)?;
        uncompress(&data, usize::MAX).map(|d| d.0).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    fn missing() -> io::Error { io::Error::from_raw_os_error(2) }

    /// The name inside the program, if the path is of it.
    pub fn name(path: &[u8]) -> Option<String> {
        let rest = path.strip_prefix(ROOT.as_bytes())?;
        if !matches!(rest.first(), None | Some(b'/')) || BUNDLE.get_or_init(open).is_none() { return None; }
        let mut parts = vec![];
        for part in std::str::from_utf8(rest).ok()?.split('/') {
            match part { "" | "." => {} ".." => { parts.pop(); } p => parts.push(p) }
        }
        Some(parts.join("/"))
    }

    /// Open a lazy VFS handle (zero I/O, zero decompression, no memfd).
    pub fn open_handle(name: &str) -> io::Result<VfsHandle> {
        match BUNDLE.get_or_init(open).as_ref().ok_or(io::ErrorKind::InvalidData)? {
            Bundle::V2(vfs) => {
                let (id, inode) = vfs.lookup(name)?;
                if inode.kind == 1 { return Err(io::Error::from_raw_os_error(21)); }
                Ok(VfsHandle { inode: id, raw_size: inode.raw_size as u64, pos: 0, cached: None, legacy: None })
            }
            Bundle::V1 { .. } => {
                let data = read(name)?;
                let len = data.len() as u64;
                Ok(VfsHandle { inode: 0, raw_size: len, pos: 0, cached: None, legacy: Some(data) })
            }
        }
    }

    /// Demand-loaded read from an open VFS handle (`at = None` updates `pos`, `at = Some(off)` is `pread`).
    pub fn read_handle(h: &mut VfsHandle, at: Option<u64>, size: u64) -> io::Result<Vec<u8>> {
        let offset = at.unwrap_or(h.pos);
        let req = usize::try_from(size.min(h.raw_size.saturating_sub(offset))).unwrap_or(0);
        let out = if let Some(ref data) = h.legacy {
            if offset >= data.len() as u64 || req == 0 { Vec::new() } else { data[offset as usize..offset as usize + req].to_vec() }
        } else {
            let Some(Bundle::V2(vfs)) = BUNDLE.get_or_init(open).as_ref() else { return Err(io::ErrorKind::InvalidData.into()); };
            let inode = vfs.inode(h.inode).ok_or(io::ErrorKind::InvalidData)?;
            vfs.read_range(inode, offset, req, &mut h.cached)?
        };
        if at.is_none() { h.pos = offset.saturating_add(out.len() as u64); }
        Ok(out)
    }

    pub fn read(name: &str) -> io::Result<Vec<u8>> {
        match BUNDLE.get_or_init(open).as_ref().ok_or(io::ErrorKind::InvalidData)? {
            Bundle::V2(vfs) => {
                let (_, inode) = vfs.lookup(name)?;
                if inode.kind == 1 { return Err(io::Error::from_raw_os_error(21)); }
                vfs.read_all(inode)
            }
            Bundle::V1 { exe, files } => {
                let Some((at, size, _)) = files.get(name) else { return Err(if list(name).is_ok() { io::Error::from_raw_os_error(21) } else { missing() }) };
                part(exe, *at, *size)
            }
        }
    }

    /// The size, or None for a folder.
    pub fn size(name: &str) -> io::Result<Option<usize>> {
        match BUNDLE.get_or_init(open).as_ref().ok_or_else(missing)? {
            Bundle::V2(vfs) => {
                let (_, inode) = vfs.lookup(name)?;
                Ok(if inode.kind == 1 { None } else { Some(inode.raw_size) })
            }
            Bundle::V1 { files, .. } => {
                files.get(name).map_or_else(|| list(name).map(|_| None), |f| Ok(Some(f.2)))
            }
        }
    }

    pub fn list(name: &str) -> io::Result<Vec<String>> {
        match BUNDLE.get_or_init(open).as_ref().ok_or_else(missing)? {
            Bundle::V2(vfs) => {
                let (_, inode) = vfs.lookup(name)?;
                vfs.list_dir(inode)
            }
            Bundle::V1 { files, .. } => {
                let dir = if name.is_empty() { String::new() } else { format!("{name}/") };
                let mut names: Vec<String> = files.range(dir.clone()..).map_while(|(k, _)| k.strip_prefix(&dir))
                    .map(|k| k.split('/').next().unwrap().into()).collect();
                names.dedup();
                if names.is_empty() { Err(if files.contains_key(name) { io::Error::from_raw_os_error(20) } else { missing() }) } else { Ok(names) }
            }
        }
    }

    /// Open a standalone `.kvfs` file (or executable with embedded KYLIXFS1) for read-only access.
    fn open_file(path: &str) -> io::Result<(VfsImage, u64)> {
        let exe = File::open(path)?;
        let meta = exe.metadata()?;
        let file_len = meta.len();
        let mtime = std::os::unix::fs::MetadataExt::mtime(&meta).max(0) as u64;
        if file_len < 80 { return Err(io::Error::new(io::ErrorKind::InvalidData, "not a KYLIXFS1 image")); }
        let mut b = [0u8; 64];
        exe.read_exact_at(&mut b, file_len - 64)?;
        if b[56..64] != *MAGIC_V2 { return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid KYLIXFS1 magic")); }
        let image_size = u64_le(&b, 0);
        if image_size < 80 || image_size > file_len { return Err(io::Error::new(io::ErrorKind::InvalidData, "invalid KYLIXFS1 size")); }
        let img = VfsImage::open(exe, image_size, file_len).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "corrupt KYLIXFS1 image"))?;
        Ok((img, mtime))
    }

    /// Mount a `.kvfs` (or embedded executable) read-only on Linux via `/dev/fuse` (`fusermount3`).
    pub fn mount_fuse(kvfs_path: &str, mountpoint: &str) -> io::Result<()> {
        use std::{ffi::c_int, os::fd::FromRawFd, os::unix::process::CommandExt, process::Command};

        #[repr(C)]
        struct IoVec { base: *mut u8, len: usize }
        #[repr(C)]
        struct MsgHdr {
            name: *mut u8, namelen: u32, _p0: u32,
            iov: *mut IoVec, iovlen: usize,
            control: *mut u8, controllen: usize,
            flags: c_int, _p1: u32,
        }
        extern "C" {
            fn socketpair(domain: c_int, ty: c_int, proto: c_int, sv: *mut c_int) -> c_int;
            fn recvmsg(fd: c_int, msg: *mut MsgHdr, flags: c_int) -> isize;
            fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
            fn close(fd: c_int) -> c_int;
            fn read(fd: c_int, buf: *mut u8, count: usize) -> isize;
            fn write(fd: c_int, buf: *const u8, count: usize) -> isize;
            fn getuid() -> u32;
            fn getgid() -> u32;
        }

        let (vfs, mtime) = open_file(kvfs_path)?;
        if !std::path::Path::new(mountpoint).is_dir() {
            return Err(io::Error::new(io::ErrorKind::NotFound, format!("{mountpoint}: not a directory")));
        }

        let mut sv = [-1i32; 2];
        if unsafe { socketpair(1, 5, 0, sv.as_mut_ptr()) } < 0 { return Err(io::Error::last_os_error()); }
        let (parent_sock, child_sock) = (sv[0], sv[1]);
        unsafe { fcntl(child_sock, 2, 0); } // clear FD_CLOEXEC so fusermount3 inherits it

        let fm = if std::path::Path::new("/usr/bin/fusermount3").exists() || std::path::Path::new("/bin/fusermount3").exists() {
            "fusermount3"
        } else {
            "fusermount"
        };
        let mut child = unsafe {
            Command::new(fm)
                .env("_FUSE_COMMFD", child_sock.to_string())
                .args(["-o", "ro,fsname=kylix_vfs,subtype=kvfs", "--", mountpoint])
                .pre_exec(move || { fcntl(child_sock, 2, 0); Ok(()) })
                .spawn()?
        };
        unsafe { close(child_sock); }

        // Receive /dev/fuse fd over SCM_RIGHTS.
        let mut dummy = [0u8; 1];
        let mut iov = IoVec { base: dummy.as_mut_ptr(), len: 1 };
        let mut cbuf = [0u64; 8];
        let mut msg = MsgHdr {
            name: null_mut(), namelen: 0, _p0: 0,
            iov: &mut iov, iovlen: 1,
            control: cbuf.as_mut_ptr() as *mut u8, controllen: std::mem::size_of_val(&cbuf),
            flags: 0, _p1: 0,
        };
        let n = unsafe { recvmsg(parent_sock, &mut msg, 0) };
        unsafe { close(parent_sock); }
        let status = child.wait()?;
        if n < 0 || !status.success() {
            return Err(io::Error::new(io::ErrorKind::Other, format!("{fm} failed to mount {mountpoint}")));
        }
        // cmsghdr on 64-bit Linux: cmsg_len: usize (8), cmsg_level: i32 (4), cmsg_type: i32 (4), data: i32 at offset 16.
        let cbytes = unsafe { std::slice::from_raw_parts(cbuf.as_ptr() as *const u8, msg.controllen) };
        if cbytes.len() < 20 { return Err(io::Error::new(io::ErrorKind::InvalidData, "missing /dev/fuse fd")); }
        let fuse_fd = i32::from_ne_bytes(cbytes[16..20].try_into().unwrap());
        let _fuse_file = unsafe { File::from_raw_fd(fuse_fd) };

        let (uid, gid) = unsafe { (getuid(), getgid()) };
        let write_attr = |out: &mut Vec<u8>, nodeid: u64, inode: Inode| {
            let is_dir = inode.kind == 1;
            let size = if is_dir { 0u64 } else { inode.raw_size as u64 };
            let blocks = size.div_ceil(512);
            let mode: u32 = if is_dir { 0o040555 } else { 0o100444 };
            let nlink: u32 = if is_dir { 2 } else { 1 };
            out.extend_from_slice(&nodeid.to_le_bytes());
            out.extend_from_slice(&size.to_le_bytes());
            out.extend_from_slice(&blocks.to_le_bytes());
            out.extend_from_slice(&mtime.to_le_bytes());
            out.extend_from_slice(&mtime.to_le_bytes());
            out.extend_from_slice(&mtime.to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes()); // atimensec
            out.extend_from_slice(&0u32.to_le_bytes()); // mtimensec
            out.extend_from_slice(&0u32.to_le_bytes()); // ctimensec
            out.extend_from_slice(&mode.to_le_bytes());
            out.extend_from_slice(&nlink.to_le_bytes());
            out.extend_from_slice(&uid.to_le_bytes());
            out.extend_from_slice(&gid.to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes()); // rdev
            out.extend_from_slice(&4096u32.to_le_bytes()); // blksize
            out.extend_from_slice(&0u32.to_le_bytes()); // flags
        };
        let reply = |unique: u64, err: i32, body: &[u8]| {
            let total = (16 + body.len()) as u32;
            let mut pkt = Vec::with_capacity(total as usize);
            pkt.extend_from_slice(&total.to_le_bytes());
            pkt.extend_from_slice(&err.to_le_bytes());
            pkt.extend_from_slice(&unique.to_le_bytes());
            pkt.extend_from_slice(body);
            let _ = unsafe { write(fuse_fd, pkt.as_ptr(), pkt.len()) };
        };

        let mut buf = vec![0u8; 135168];
        let mut cached: Option<(u32, u32, Vec<u8>)> = None; // (inode_id, block_idx, data)
        loop {
            let n = unsafe { read(fuse_fd, buf.as_mut_ptr(), buf.len()) };
            if n < 0 {
                let e = io::Error::last_os_error();
                if e.kind() == io::ErrorKind::Interrupted { continue; }
                if e.raw_os_error() == Some(19) { break; } // ENODEV: unmounted
                return Err(e);
            }
            let n = n as usize;
            if n < 40 { continue; }
            let opcode = u32_le(&buf, 4);
            let unique = u64_le(&buf, 8);
            let nodeid = u64_le(&buf, 16);
            let body = &buf[40..n];
            let vfs_id = nodeid.saturating_sub(1) as u32;

            match opcode {
                26 => { // FUSE_INIT
                    let mut out = vec![0u8; 64];
                    out[0..4].copy_from_slice(&7u32.to_le_bytes());
                    out[4..8].copy_from_slice(&23u32.to_le_bytes());
                    out[8..12].copy_from_slice(&131072u32.to_le_bytes()); // max_readahead
                    out[20..24].copy_from_slice(&65536u32.to_le_bytes()); // max_write
                    out[24..28].copy_from_slice(&1u32.to_le_bytes()); // time_gran
                    reply(unique, 0, &out);
                }
                2 | 42 => {} // FUSE_FORGET / FUSE_BATCH_FORGET (no reply)
                38 => { reply(unique, 0, &[]); break; } // FUSE_DESTROY
                1 => { // FUSE_LOOKUP
                    let name = body.split(|&b| b == 0).next().unwrap_or(&[]);
                    let Some(parent) = vfs.inode(vfs_id) else { reply(unique, -2, &[]); continue; };
                    if parent.kind != 1 { reply(unique, -20, &[]); continue; }
                    let (mut lo, mut hi) = (0usize, parent.stored_size);
                    let mut found = None;
                    while lo < hi {
                        let mid = lo + ((hi - lo) >> 1);
                        let Some((ename, cid)) = vfs.dir_entry(parent.data_off + mid) else { break; };
                        match ename.cmp(name) {
                            std::cmp::Ordering::Equal => { found = Some(cid); break; }
                            std::cmp::Ordering::Less => lo = mid + 1,
                            std::cmp::Ordering::Greater => hi = mid,
                        }
                    }
                    let Some(cid) = found else { reply(unique, -2, &[]); continue; };
                    let Some(cinode) = vfs.inode(cid) else { reply(unique, -2, &[]); continue; };
                    let cnode = cid as u64 + 1;
                    let mut out = Vec::with_capacity(128);
                    out.extend_from_slice(&cnode.to_le_bytes());
                    out.extend_from_slice(&1u64.to_le_bytes()); // generation
                    out.extend_from_slice(&3600u64.to_le_bytes()); // entry_valid
                    out.extend_from_slice(&3600u64.to_le_bytes()); // attr_valid
                    out.extend_from_slice(&0u32.to_le_bytes());
                    out.extend_from_slice(&0u32.to_le_bytes());
                    write_attr(&mut out, cnode, cinode);
                    reply(unique, 0, &out);
                }
                3 => { // FUSE_GETATTR
                    let Some(inode) = vfs.inode(vfs_id) else { reply(unique, -2, &[]); continue; };
                    let mut out = Vec::with_capacity(104);
                    out.extend_from_slice(&3600u64.to_le_bytes());
                    out.extend_from_slice(&0u32.to_le_bytes());
                    out.extend_from_slice(&0u32.to_le_bytes());
                    write_attr(&mut out, nodeid, inode);
                    reply(unique, 0, &out);
                }
                14 | 27 => { // FUSE_OPEN / FUSE_OPENDIR
                    let mut out = Vec::with_capacity(16);
                    out.extend_from_slice(&nodeid.to_le_bytes());
                    out.extend_from_slice(&1u32.to_le_bytes()); // FOPEN_KEEP_CACHE
                    out.extend_from_slice(&0u32.to_le_bytes());
                    reply(unique, 0, &out);
                }
                15 => { // FUSE_READ
                    if body.len() < 20 { reply(unique, -22, &[]); continue; }
                    let offset = u64_le(body, 8);
                    let size = u32_le(body, 16) as usize;
                    let Some(inode) = vfs.inode(vfs_id) else { reply(unique, -2, &[]); continue; };
                    let mut blk_cache = match cached.take() {
                        Some((id, blk, data)) if id == vfs_id => Some((blk, data)),
                        _ => None,
                    };
                    match vfs.read_range(inode, offset, size, &mut blk_cache) {
                        Ok(data) => {
                            if let Some((blk, bdata)) = blk_cache { cached = Some((vfs_id, blk, bdata)); }
                            reply(unique, 0, &data);
                        }
                        Err(_) => reply(unique, -5, &[]),
                    }
                }
                28 => { // FUSE_READDIR
                    if body.len() < 20 { reply(unique, -22, &[]); continue; }
                    let offset = u64_le(body, 8) as usize;
                    let size = u32_le(body, 16) as usize;
                    let Some(inode) = vfs.inode(vfs_id) else { reply(unique, -2, &[]); continue; };
                    if inode.kind != 1 { reply(unique, -20, &[]); continue; }
                    let mut out = Vec::new();
                    let total_entries = 2 + inode.stored_size;
                    for idx in offset..total_entries {
                        let (ino, ty, name): (u64, u32, &[u8]) = if idx == 0 {
                            (nodeid, 4, b".")
                        } else if idx == 1 {
                            (1, 4, b"..")
                        } else {
                            let Some((ename, cid)) = vfs.dir_entry(inode.data_off + (idx - 2)) else { break; };
                            let ty = vfs.inode(cid).map_or(8, |c| if c.kind == 1 { 4 } else { 8 });
                            (cid as u64 + 1, ty, ename)
                        };
                        let ent_len = (24 + name.len() + 7) & !7;
                        if out.len() + ent_len > size { break; }
                        out.extend_from_slice(&ino.to_le_bytes());
                        out.extend_from_slice(&((idx + 1) as u64).to_le_bytes());
                        out.extend_from_slice(&(name.len() as u32).to_le_bytes());
                        out.extend_from_slice(&ty.to_le_bytes());
                        out.extend_from_slice(name);
                        out.resize(out.len() + (ent_len - 24 - name.len()), 0);
                    }
                    reply(unique, 0, &out);
                }
                17 => { // FUSE_STATFS
                    let mut out = vec![0u8; 80];
                    let blocks = (vfs.data.len() as u64).div_ceil(4096);
                    out[0..8].copy_from_slice(&blocks.to_le_bytes());
                    out[24..32].copy_from_slice(&(vfs.inode_count as u64).to_le_bytes());
                    out[40..44].copy_from_slice(&4096u32.to_le_bytes());
                    out[44..48].copy_from_slice(&255u32.to_le_bytes());
                    out[48..52].copy_from_slice(&4096u32.to_le_bytes());
                    reply(unique, 0, &out);
                }
                18 | 29 | 25 | 20 | 34 => reply(unique, 0, &[]), // RELEASE/RELEASEDIR/FLUSH/FSYNC/ACCESS
                4 | 8 | 9 | 10 | 11 | 12 | 13 | 16 | 21 | 35 | 47 => reply(unique, -30, &[]), // write ops -> EROFS
                _ => reply(unique, -38, &[]), // ENOSYS (causes kernel fallback e.g. READDIRPLUS -> READDIR)
            }
        }
        Ok(())
    }
}

/// The installation that holds a program: found by its path, following one link at a time.
fn find_root(program: &str) -> Option<PathBuf> {
    let mut path = if program.contains('/') { PathBuf::from(program) } else {
        env::split_paths(&env::var_os("PATH")?).map(|d| d.join(program)).find(|p| p.is_file())?
    };
    for _ in 0..32 {
        let dir = path.parent()?.to_path_buf();
        let near = [dir.join("otp"), dir.join("../otp"), dir.join(".."), dir.join("../..")];
        if let Some(root) = near.iter().find(|d| d.join(ERTS).is_dir() && d.join("lib").is_dir()) { return root.canonicalize().ok(); }
        path = dir.join(fs::read_link(&path).ok()?);
    }
    None
}

/// The arguments of escript.c: options before the script, then those in its `%%!` line.
fn escript_args(args: Vec<String>) -> Vec<String> {
    let mut args = args.into_iter().peekable();
    let (mut emu, mut options): (Vec<String>, Vec<String>) = (vec![], vec![]);
    while let Some(a) = args.next_if(|a| a.starts_with(['-', '+'])) {
        if a.starts_with('+') { emu.push(a); } else { options.push(a); }
    }
    let script = args.next().map(|s| {
        if s.contains('/') || Path::new(&s).is_file() { return s; }
        let found = env::var_os("PATH").and_then(|p| env::split_paths(&p).map(|d| d.join(&s)).find(|f| f.is_file()));
        found.map_or(s, |f| f.to_string_lossy().into_owned())
    });
    if let Some(script) = &script {
        use std::io::BufRead;
        if let Ok(file) = fs::File::open(script) {
            let mut lines = std::io::BufReader::new(file).split(b'\n').take(3);
            while let Some(Ok(line)) = lines.next() {
                let line = String::from_utf8_lossy(&line).into_owned();
                let line = line.trim_start_matches([' ', '\t']);
                if let Some(extra) = line.strip_prefix("%%!") { emu.extend(split_args(extra)); break; }
                if !line.starts_with(['%', '#']) { break; }
            }
        }
    }
    let mut all: Vec<String> = ["+B", "-boot", "no_dot_erlang", "-noshell"].map(String::from).into();
    all.append(&mut emu);
    all.extend(["-run", "escript", "start", "-extra"].map(String::from));
    all.append(&mut options);
    all.extend(script);
    all.extend(args);
    all
}

/// Split the text of ERL_FLAGS or of an -args_file as erlexec does.
fn split_args(text: &str) -> Vec<String> {
    let (mut out, mut word, mut quote): (Vec<String>, Option<String>, Option<char>) = (vec![], None, None);
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        match (quote, c) {
            (Some(q), c) if c == q => quote = None,
            (Some('\''), c) => word.get_or_insert_default().push(c),
            (_, '\\') => word.get_or_insert_default().extend(chars.next()),
            (Some(_), c) => word.get_or_insert_default().push(c),
            (None, '\'' | '"') => { quote = Some(c); word.get_or_insert_default(); }
            (None, '#') if word.is_none() => { chars.by_ref().find(|c| *c == '\n'); }
            (None, c) if c.is_whitespace() => out.extend(word.take()),
            (None, c) => word.get_or_insert_default().push(c),
        }
    }
    out.extend(word);
    out
}

fn expand_args(args: Vec<String>, depth: usize, out: &mut Vec<String>) {
    let mut args = args.into_iter();
    while let Some(a) = args.next() {
        match a.as_str() {
            "-extra" => { out.push(a); out.extend(args); return; }
            "-args_file" => {
                let file = args.next().unwrap_or_default();
                let text = fs::read_to_string(&file).ok().filter(|_| depth < 32)
                    .unwrap_or_else(|| { eprintln!("Cannot open arguments file \"{file}\""); std::process::exit(1) });
                expand_args(split_args(&text), depth + 1, out);
            }
            _ => out.push(a),
        }
    }
}

/// erlexec and beam.smp: run `erl_init` with the arguments that `init` expects.
fn run_erl(program: &str, name: &str, args: Vec<String>) {
    let inherited = |var: &str| if matches!(name, "erlexec" | "beam.smp") { env::var(var).ok() } else { None };
    // It does not depend on the Erlang of the computer, nor changes it for the programs that it starts.
    let bundled = name == "bundle";
    let root = inherited("ROOTDIR").or_else(|| bundled.then(|| bundle::ROOT.into())).or_else(|| env::var("ERL_ROOTDIR").ok()).or_else(|| Some(find_root(program)?.to_string_lossy().into_owned()))
        .unwrap_or_else(|| { eprintln!("Missing OTP runtime for {program}. Run make otp or install the full release."); std::process::exit(1) });
    let bindir = inherited("BINDIR").unwrap_or_else(|| format!("{root}/{ERTS}/bin"));
    let progname = inherited("PROGNAME").unwrap_or_else(|| "erl".into());

    let variable = |v: &str| if bundled { vec![] } else { split_args(&env::var(v).unwrap_or_default()) };
    let mut all = variable("ERL_AFLAGS");
    // What follows -extra belongs to the program.
    let extra = args.iter().position(|a| a == "-extra").unwrap_or(args.len());
    let (own, extra) = args.split_at(extra);
    all.extend(own.iter().cloned());
    for v in ["ERL_FLAGS", "ERL_OTP29_FLAGS", "ERL_ZFLAGS"] { all.extend(variable(v)); }
    all.extend(extra.iter().cloned());
    let mut args = vec![];
    expand_args(all, 0, &mut args);

    let mut boot: Vec<String> = ["-root", &root, "-bindir", &bindir, "-progname", &progname, "--", "-home",
        &env::var("HOME").unwrap_or_else(|_| "/".into()), "--"].map(String::from).into();
    let mut args = args.into_iter().peekable();
    let (mut distributed, mut start_epmd, mut detached, mut ignore_break) = (false, true, false, false);
    while let Some(a) = args.next() {
        match a.as_str() {
            "-extra" => { boot.push(a); boot.extend(args); break; }
            "-version" => { eprintln!("Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version {}", &ERTS[5..]); return; }
            "-env" => if let (Some(k), Some(v)) = (args.next(), args.next()) { env::set_var(k, v); },
            "-emu_type" | "-emu_flavor" => { args.next(); }
            "-smp" => { args.next_if(|v| matches!(v.as_str(), "auto" | "enable" | "disable")); }
            "-detached" => { detached = true; boot.extend(["-noshell".into(), "-noinput".into()]); }
            "+Bi" => ignore_break = true,
            // Tuning of the C emulator. Those without a value carry it, or need none.
            _ if a.starts_with('+') => {
                let alone = matches!(a.as_str(), "+c" | "+d" | "+l" | "+v" | "+V" | "+w" | "+sbtu") || a.starts_with("+B") || a.starts_with("+fn");
                if !alone && !(a.len() > 2 && a[2..].starts_with(|c: char| c.is_ascii_digit())) { args.next_if(|v| !v.starts_with(['-', '+'])); }
            }
            _ => {
                if a == "-name" || a == "-sname" { distributed = true; }
                if a == "-start_epmd" { start_epmd = args.peek().is_none_or(|v| v != "false"); }
                boot.push(a);
            }
        }
    }
    // For programs started by this one, as erlexec does.
    if !bundled {
        env::set_var("ROOTDIR", &root);
        env::set_var("BINDIR", &bindir);
        env::set_var("PROGNAME", &progname);
        env::set_var("EMU", "beam");
        let path = env::var("PATH").unwrap_or_default();
        if !path.split(':').any(|d| d == bindir) { env::set_var("PATH", format!("{bindir}:{root}/bin:{path}")); }
    }
    // Before the ones given: those after -extra belong to the program.
    if let Ok(port) = env::var("ERL_EPMD_PORT") { boot.splice(0..0, ["-epmd_port".into(), port]); }
    if detached && !DETACHED.load(std::sync::atomic::Ordering::Relaxed) {
        // It was in ERL_FLAGS or in a file: start again, with it in the arguments.
        use std::os::unix::process::CommandExt;
        let mut all = env::args_os();
        let e = std::process::Command::new("/proc/self/exe").arg0(all.next().unwrap()).arg("-detached").args(all).exec();
        eprintln!("erl: cannot start again: {e}");
        std::process::exit(1);
    }
    if distributed && start_epmd { epmd::start(); }

    let mut vm = Vm::new();
    vm.ttys.noshell = boot.iter().take_while(|a| *a != "-extra").any(|a| a == "-noshell");
    signals::init();
    if ignore_break { signals::ignore_break(); }
    for (name, bytes) in kylix_bif::ERTS_MODULES {
        if let Err(e) = vm.load_module_bytes(bytes) { eprintln!("Module {name} of the runtime is not valid: {e:?}"); std::process::exit(1); }
    }
    if let Err(e) = vm.load_helpers(&env::var("KYLIX_HELPERS").unwrap_or_default()) { eprintln!("KYLIX_HELPERS: {e}"); std::process::exit(1); }
    let (init, start, boot_mod) = (vm.intern("erl_init"), vm.intern("start"), vm.intern("init"));
    let boot = Term::list(boot.into_iter().map(|a| Term::Bin(BinVal::from_bytes(a.into_bytes()))).collect());
    let root_pid = vm.spawn_mfa(init, start, &[Term::Atom(boot_mod), boot]).expect("the runtime has erl_init");
    if let Err(e) = vm.run_scheduler(root_pid) {
        let text = |t: &Term| kylix_bif::format_term(t, &vm.atoms);
        eprintln!("kylix_vm runtime error: {}:{}", vm.atoms.get(e.class), text(&e.reason));
        if let Trace::Full(trace) = &e.trace {
            for entry in trace.to_vec().unwrap_or_default() { eprintln!("  {}", text(&entry)); }
        }
        std::process::exit(1);
    }
    if vm.flush_at_end { vm.flush_ports(); }
    if env::var_os("KYLIX_POOLS_REPORT").is_some() { memory::report(); }
    std::process::exit(vm.halted.unwrap_or(0));
}

/// The Erlang Port Mapper Daemon: the registry of the nodes in this host.
pub mod epmd {
    use std::collections::BTreeMap;
    use std::io::{self, Read, Write};
    use std::net::{IpAddr, Shutdown, TcpListener, TcpStream};
    use std::process::{Command, Stdio};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    /// Port and the rest of the registration, as asked for later.
    type Nodes = Arc<Mutex<BTreeMap<Vec<u8>, (u16, Vec<u8>)>>>;

    fn port() -> u16 { std::env::var("ERL_EPMD_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(4369) }

    /// Start the daemon unless there is one.
    pub fn start() {
        use std::os::unix::process::CommandExt;
        if TcpStream::connect(("127.0.0.1", port())).is_ok() { return; }
        let _ = crate::port_program::launch(Command::new("/proc/self/exe").arg0("epmd").arg("-daemon").stdin(Stdio::null())).map(|mut c| c.wait());
    }

    pub fn main(args: &[String]) {
        let (mut port, mut daemon, mut request) = (port(), false, None);
        let mut addresses: Vec<IpAddr> = std::env::var("ERL_EPMD_ADDRESS").unwrap_or_default().split(',').filter_map(|a| a.parse().ok()).collect();
        let mut it = args.iter();
        while let Some(a) = it.next() {
            match a.as_str() {
                "-daemon" => daemon = true,
                "-port" => port = it.next().and_then(|p| p.parse().ok()).unwrap_or(port),
                "-address" => addresses = it.next().map(|l| l.split(',').filter_map(|a| a.parse().ok()).collect()).unwrap_or_default(),
                "-names" => request = Some(b'n'),
                "-kill" => request = Some(b'k'),
                "-d" | "-debug" | "-relaxed_command_check" => {}
                _ => { eprintln!("usage: epmd [-daemon] [-port No] [-address List] [-names | -kill]"); std::process::exit(1) }
            }
        }
        if let Some(request) = request {
            let Ok(text) = ask(port, request) else {
                println!("epmd: Cannot connect to local epmd");
                std::process::exit(1)
            };
            match request {
                b'k' => println!("{}", if text == b"OK" { "Killed" } else { "Killing not allowed - living nodes in database." }),
                _ => print!("epmd: up and running on port {port} with data:\n{}", String::from_utf8_lossy(text.get(4..).unwrap_or_default())),
            }
            return;
        }
        if addresses.is_empty() { addresses.push("0.0.0.0".parse().unwrap()); }
        else if !addresses.iter().any(|a| a.is_loopback()) { addresses.push("127.0.0.1".parse().unwrap()); }
        let listeners: Vec<_> = addresses.iter().map(|a| TcpListener::bind((*a, port))).collect::<Result<_, _>>().unwrap_or_else(|e| {
            // Another daemon won the race.
            if daemon && e.kind() == io::ErrorKind::AddrInUse { std::process::exit(0) }
            eprintln!("epmd: {e}");
            std::process::exit(1)
        });
        if daemon && !super::detach() { return; }
        let nodes = Nodes::default();
        let threads: Vec<_> = listeners.into_iter().map(|listener| {
            let nodes = nodes.clone();
            std::thread::spawn(move || for stream in listener.incoming().flatten() {
                let nodes = nodes.clone();
                std::thread::spawn(move || { let _ = serve(stream, port, &nodes); });
            })
        }).collect();
        for t in threads { let _ = t.join(); }
    }

    fn ask(port: u16, request: u8) -> io::Result<Vec<u8>> {
        let mut s = TcpStream::connect(("127.0.0.1", port))?;
        s.write_all(&[0, 1, request])?;
        let mut reply = vec![];
        s.read_to_end(&mut reply)?;
        Ok(reply)
    }

    fn serve(mut s: TcpStream, port: u16, nodes: &Nodes) -> io::Result<()> {
        s.set_read_timeout(Some(Duration::from_secs(60)))?;
        let mut len = [0; 2];
        s.read_exact(&mut len)?;
        let mut request = vec![0; u16::from_be_bytes(len) as usize];
        s.read_exact(&mut request)?;
        let local = s.peer_addr()?.ip().to_canonical().is_loopback();
        match request.split_first() {
            // ALIVE2_REQ: port, type, protocol, versions, name and extra.
            Some((b'x', body)) if body.len() >= 10 && local => {
                let size = u16::from_be_bytes([body[8], body[9]]) as usize;
                let Some(name) = body.get(10..10 + size) else { return Ok(()) };
                let creation = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u32 | 4;
                let new = {
                    let mut nodes = nodes.lock().unwrap();
                    let new = !nodes.contains_key(name);
                    if new { nodes.insert(name.to_vec(), (u16::from_be_bytes([body[0], body[1]]), body.to_vec())); }
                    new
                };
                // Nodes from OTP 23 on take a creation of 32 bits.
                let new_reply = u16::from_be_bytes([body[4], body[5]]) >= 6;
                let mut reply = vec![if new_reply { b'v' } else { b'y' }, !new as u8];
                if new_reply { reply.extend(creation.to_be_bytes()); } else { reply.extend((creation as u16 % 3 + 1).to_be_bytes()); }
                s.write_all(&reply)?;
                if new {
                    // The registration lasts as long as the connection.
                    s.set_read_timeout(None)?;
                    while matches!(s.read(&mut len), Ok(1..)) {}
                    nodes.lock().unwrap().remove(name);
                }
            }
            // PORT_PLEASE2_REQ
            Some((b'z', name)) => {
                let node = nodes.lock().unwrap().get(name).cloned();
                match node {
                    Some((_, data)) => { s.write_all(&[b'w', 0])?; s.write_all(&data)?; }
                    None => s.write_all(&[b'w', 1])?,
                }
            }
            Some((b'n', _)) => {
                let mut reply = (port as u32).to_be_bytes().to_vec();
                for (name, (port, _)) in nodes.lock().unwrap().iter() {
                    reply.extend(format!("name {} at port {port}\n", String::from_utf8_lossy(name)).bytes());
                }
                s.write_all(&reply)?;
            }
            Some((b'k', _)) if local => {
                let idle = nodes.lock().unwrap().is_empty();
                s.write_all(if idle { b"OK" } else { b"NO" })?;
                if idle { let _ = s.shutdown(Shutdown::Both); std::process::exit(0); }
            }
            _ => {}
        }
        Ok(())
    }
}

// os:set_signal/2 and the delivery of signals to erl_signal_server (sys.c).
pub mod signals {
    use crate::*;
    use std::ffi::c_int;
    use std::sync::atomic::{AtomicU32, Ordering};

    #[repr(C)]
    struct Action { handler: usize, mask: [u64; 16], flags: c_int, restorer: usize }
    extern "C" { fn sigaction(signum: c_int, new: *const Action, old: *mut Action) -> c_int; }
    const DEFAULT: usize = 0;
    const IGNORE: usize = 1;

    const SIGNALS: &[(&str, c_int)] = &[
        ("sighup", 1), ("sigquit", 3), ("sigabrt", 6), ("sigusr1", 10), ("sigusr2", 12), ("sigalrm", 14), ("sigterm", 15),
        ("sigchld", 17), ("sigcont", 18), ("sigstop", 19), ("sigtstp", 20), ("sigwinch", 28),
    ];

    /// One bit per signal received since the last poll.
    static PENDING: AtomicU32 = AtomicU32::new(0);
    extern "C" fn received(signum: c_int) { PENDING.fetch_or(1 << signum, Ordering::Relaxed); }

    fn set(signum: c_int, option: &str) {
        let handler = match option { "handle" => received as extern "C" fn(c_int) as usize, "ignore" => IGNORE, _ => DEFAULT };
        // On the stack for signals (0x8000000): the one of the VM may be compressed at that point. The
        // call that it interrupts goes on (0x10000000).
        let action = Action { handler, mask: [0; 16], flags: 0x1800_0000, restorer: 0 };
        unsafe { sigaction(signum, &action, std::ptr::null_mut()); }
    }

    /// Leaves all signals to the other threads.
    pub fn block() {
        extern "C" { fn pthread_sigmask(how: c_int, set: *const [u64; 16], old: *mut [u64; 16]) -> c_int; }
        let mut all = [u64::MAX; 16];
        all[0] &= !(1 << 10 | 1 << 6); // SIGSEGV and SIGBUS: a page that is not there, in any thread
        unsafe { pthread_sigmask(0, &all, std::ptr::null_mut()); }
    }

    /// The signals ERTS itself handles from the start.
    pub fn init() { for signum in [3, 10, 15] { set(signum, "handle"); } }

    /// +Bi: Ctrl+C and the other keys of the terminal do nothing, not even to the programs started here.
    pub fn ignore_break() { for signum in [2, 3, 20] { set(signum, "ignore"); } }

    /// False when the signal or the option is unknown.
    pub fn set_signal(name: &str, option: &str) -> bool {
        match SIGNALS.iter().find(|s| s.0 == name) {
            Some((_, signum)) if matches!(option, "default" | "handle" | "ignore") => { set(*signum, option); true }
            _ => false,
        }
    }

    impl Vm {
        pub fn deliver_signals(&mut self) {
            if PENDING.load(Ordering::Relaxed) == 0 { return; }
            let pending = PENDING.swap(0, Ordering::Relaxed);
            let server = self.intern("erl_signal_server");
            for (name, signum) in SIGNALS.iter().filter(|s| pending & 1 << s.1 != 0) {
                let msg = Term::tuple(vec![Term::Atom(self.intern("notify")), Term::Atom(self.intern(name))]);
                // Nobody can handle it before the kernel application is up.
                if self.send_msg(&Term::Atom(server), msg).is_err() { std::process::exit(128 + signum); }
            }
        }
    }
}

// Optional local JInterface transport. Only the scheduler touches Erlang terms.
