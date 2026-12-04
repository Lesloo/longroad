//! Host memory for the textures the title fills, and for their staging
//! buffers, cut from blocks made once.
//!
//! Each such texture had an allocation of its own and its staging buffer
//! another. On an RX 7900 XTX an allocation takes about 310 microseconds
//! whatever its size, on one thread (`texture::allocation_costs`), and a
//! texture cut from a block 6: the pass that makes the textures shaders
//! pick by index (`draw.rs` `heap_textures`) got through 350-500 of the
//! 24,000 queued when the world loads in each of its 250 ms turns, some
//! forty seconds of a world without its textures.
//! `LONGROAD_TEXTURE_POOL=0` makes every one an allocation of its own again.
//!
//! A piece given back is used again only two seconds later (nothing the card
//! was told before that is still running: Windows resets a card that takes
//! that long over one submission), and by then no list names it (the owners' rule, as for allocations of their own): a
//! texture's piece comes back when the last reference to the host texture
//! goes (an object of ours the texture holds says so), a staging buffer's
//! when the last list that recorded its copy is reset.

use std::collections::{BTreeMap, VecDeque};
use std::ffi::c_void;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU32, AtomicU64, AtomicUsize, Ordering};

use windows::Win32::Graphics::Direct3D12::*;
use windows::core::{GUID, HRESULT, IUnknown, Interface};

/// Bytes of a block; pieces of more than half of one are not pooled (with
/// blocks made ahead, [`ahead`]: of more than one).
const BLOCK: u64 = 64 << 20;
/// Blocks with nothing in them that are kept.
const SPARE: usize = 2;
/// The same while the card has room ([`room`]): 4 GiB of them.
const SPARE_KEPT: usize = 64;
/// The same of blocks of staging buffers, which are the PC's memory: run
/// crash-1 held 5.2 GB of them.
const STAGING_KEPT: usize = 8;
/// How many are kept now.
static SPARES: AtomicUsize = AtomicUsize::new(SPARE);

/// Sets how many empty blocks stay, by the card's memory (budget and use):
/// [`SPARE_KEPT`] below 85 % ([`crate::host::keep_freed`]), else [`SPARE`].
/// Asked once a second.
pub(crate) fn room(memory: Option<[u64; 4]>) {
    let pressure = crate::residency::pressured();
    let limit = spares(memory, crate::host::keep_freed() && !pressure);
    SPARES.store(limit, Ordering::Relaxed);
    let tick = now();
    // A full pool can become idle while another subsystem needs the VRAM.
    // A busy allocator observes the new limit on its next allocation or tick.
    if let Ok(mut pool) = TEXTURES.try_lock() {
        pool.reclaim(tick, limit, true);
    }
    if let Ok(mut pool) = SMALL.try_lock() {
        pool.reclaim(tick, limit, true);
    }
    if let Ok(mut pool) = STAGING.try_lock() {
        let staging_limit = if crate::residency::critical_commit() {
            0
        } else if pressure {
            1
        } else {
            limit
        };
        pool.reclaim(tick, staging_limit, true);
    }
    // The parked blocks are the PC's memory: one empty block kept at most,
    // none under pressure.
    if park_on()
        && let Ok(mut pool) = PARKED.try_lock()
    {
        let parked_limit = if pressure || crate::residency::critical_commit() { 0 } else { PARK_SPARE };
        pool.reclaim(tick, parked_limit, true);
    }
    if stats_on() {
        static ASKED: AtomicU64 = AtomicU64::new(0);
        if ASKED.fetch_add(1, Ordering::Relaxed).is_multiple_of(5) {
            stats();
        }
    }
}

fn spares(memory: Option<[u64; 4]>, keep: bool) -> usize {
    match memory {
        Some([budget, used, ..]) if keep && u128::from(used) * 100 < u128::from(budget) * 85 => SPARE_KEPT,
        _ => SPARE,
    }
}

/// Milliseconds until a piece given back is used again. (It was three
/// frames, a tenth of a second while the title shows a loading screen at 30
/// a second, with up to 18 submissions in the air.)
const REST: u64 = 2500;

fn now() -> u64 {
    crate::host::now_ms()
}

pub(crate) fn on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("LONGROAD_TEXTURE_POOL").is_none_or(|v| v != "0"))
}

/// How many blocks of textures are made ahead, so that one has been there
/// for a while when its first piece is taken (`LONGROAD_RIPE_BLOCKS`, 12;
/// 0: none, and new blocks are used at once, as before).
///
/// A page fault of lists already on the card, in a texture made the same
/// tenth of a second as the first piece of a block made for it, lost the
/// device in runs n08 and n11 (2026-11-25): the title gives a slot that
/// those lists read by index a new texture. Why the card does not have the
/// new block's addresses yet is not known (n11 waited for `MakeResident`;
/// `indirect::tests::new_blocks_under_readers` never loses it). A block that
/// every submission begun before its making has left behind ([`Ripe`]) has
/// no such lists: pieces are cut from those first.
fn ahead() -> usize {
    static AHEAD: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *AHEAD.get_or_init(|| std::env::var("LONGROAD_RIPE_BLOCKS").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(12))
}

/// Submissions begun and finished ([`crate::host::submissions`]), and how
/// many blocks to make ahead (0: every block is ripe at once).
#[derive(Clone, Copy)]
struct Ripe {
    started: u64,
    finished: u64,
    ahead: usize,
}

impl Ripe {
    const ALL: Ripe = Ripe { started: 0, finished: 0, ahead: 0 };

    fn now() -> Ripe {
        let (started, finished) = crate::host::submissions();
        // Not more than are kept ([`room`]): they would go and be made again.
        Ripe { started, finished, ahead: ahead().min(SPARES.load(Ordering::Relaxed)) }
    }

    fn is<B>(self, block: &Block<B>) -> bool {
        self.ahead == 0 || block.made <= self.finished
    }
}

/// Pieces cut from blocks that were not ripe, for want of a ripe one.
static UNRIPE: AtomicU64 = AtomicU64::new(0);

/// The free ranges of a block: start and length, never two that touch.
struct Ranges(BTreeMap<u64, u64>);

impl Ranges {
    fn new(size: u64) -> Ranges {
        Ranges(BTreeMap::from([(0, size)]))
    }

    /// The tightest place for `len` bytes at a multiple of `align`: the free
    /// range with the least left over after the alignment, the lowest such on
    /// a tie; an exact fit ends the look. First-fit took the lowest place
    /// always, so small pieces were cut from a block's big ranges while its
    /// small holes stayed, and the holes never joined into a whole block to
    /// give back. (Port of foxhound b90bb90c, readmet3xt-lab, 2026-11-30.)
    fn place(&self, len: u64, align: u64) -> Option<(u64, u64, u64)> {
        let mut best: Option<(u64, u64, u64, u64)> = None;
        for (&start, &size) in &self.0 {
            let at = start.next_multiple_of(align);
            if at + len > start + size {
                continue;
            }
            let leftover = start + size - at - len;
            if leftover == 0 {
                return Some((start, size, at));
            }
            // Ascending starts: a strict less keeps the lowest on a tie.
            if best.is_none_or(|(left, ..)| leftover < left) {
                best = Some((leftover, start, size, at));
            }
        }
        best.map(|(_, start, size, at)| (start, size, at))
    }

    /// Takes the tightest place for `len` bytes at a multiple of `align` ([`Ranges::place`]).
    fn take(&mut self, len: u64, align: u64) -> Option<u64> {
        let (start, size, at) = self.place(len, align)?;
        self.0.remove(&start);
        if at > start {
            self.0.insert(start, at - start);
        }
        if at + len < start + size {
            self.0.insert(at + len, start + size - at - len);
        }
        Some(at)
    }

    fn give(&mut self, mut start: u64, mut len: u64) {
        if let Some((&before, &size)) = self.0.range(..start).next_back()
            && before + size == start
        {
            self.0.remove(&before);
            (start, len) = (before, len + size);
        }
        if let Some(size) = self.0.remove(&(start + len)) {
            len += size;
        }
        self.0.insert(start, len);
    }

    fn whole(&self, size: u64) -> bool {
        self.0.get(&0) == Some(&size)
    }
}

/// A part of a block.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Piece {
    block: usize,
    start: u64,
    len: u64,
}

struct Block<B> {
    memory: B,
    free: Ranges,
    /// The end of the highest piece ever taken: above it the memory is as
    /// it was made (zeros).
    used_to: u64,
    /// The newest submission begun when it was made ([`Ripe`]).
    made: u64,
    /// When that was (ms).
    #[cfg_attr(not(feature = "diagnostics"), allow(dead_code))]
    since: u64,
}

struct Pool<B> {
    /// `None`: a block let go, its place to be used again.
    blocks: Vec<Option<Block<B>>>,
    /// Pieces given back, and when each may be used again.
    resting: VecDeque<(u64, Piece)>,
    /// Bytes of the pieces resting: free in the blocks, but not to be taken
    /// until each has rested ([`REST`]).
    resting_bytes: u64,
    /// The empty blocks it was last told to keep, and the most it keeps.
    spare: usize,
    most: usize,
    retry_growth_at: u64,
}

impl<B: Clone> Pool<B> {
    const fn new(most: usize) -> Pool<B> {
        Pool { blocks: Vec::new(), resting: VecDeque::new(), resting_bytes: 0, spare: 0, most, retry_growth_at: 0 }
    }

    /// A piece of `len` bytes and the memory it lies in, and whether that
    /// part was ever used before; `make` makes a block when none has room.
    fn take(&mut self, len: u64, align: u64, now: u64, make: impl FnMut() -> Option<B>) -> Option<(Piece, B, bool)> {
        self.take_ripe(len, align, now, Ripe::ALL, make)
    }

    /// The same from a block that is ripe, if one has room; `make` makes one
    /// ahead too, when few are empty.
    fn take_ripe(
        &mut self,
        len: u64,
        align: u64,
        now: u64,
        ripe: Ripe,
        mut make: impl FnMut() -> Option<B>,
    ) -> Option<(Piece, B, bool)> {
        // With blocks made ahead, what would be an allocation of its own (and
        // new when the card first reads it) lies in one of those too.
        if len == 0 || len > if ripe.ahead > 0 { BLOCK } else { BLOCK / 2 } {
            return None;
        }
        self.rested(now);
        let mut found = None;
        for (i, block) in self.blocks.iter_mut().enumerate() {
            if let Some(block) = block
                && ripe.is(block)
                && let Some(start) = block.free.take(len, align)
            {
                found = Some((i, start));
                break;
            }
        }
        if found.is_none() && ripe.ahead > 0 {
            // The one that has been there the longest.
            let mut unripe: Vec<(u64, usize)> =
                self.blocks.iter().enumerate().filter_map(|(i, b)| Some((b.as_ref()?.made, i))).collect();
            unripe.sort_unstable();
            found = unripe.into_iter().find_map(|(_, i)| Some((i, self.blocks[i].as_mut()?.free.take(len, align)?)));
        }
        // A failed 64 MiB block must not trigger another driver call for each
        // small texture. Existing free ranges remain usable during backoff.
        let (i, start) = match found {
            Some(found) => found,
            None => {
                let memory = self.grow(now, &mut make)?;
                let i = self.add(memory, ripe.started);
                (i, self.blocks[i].as_mut()?.free.take(len, align)?)
            }
        };
        if ripe.ahead > 0 {
            if !ripe.is(self.blocks[i].as_ref()?) {
                let n = UNRIPE.fetch_add(1, Ordering::Relaxed) + 1;
                if n.is_power_of_two() {
                    tracing::info!("textures cut from blocks made while lists ran that still run: {n}");
                }
            }
            let empty = self.blocks.iter().flatten().filter(|b| b.free.whole(BLOCK)).count();
            if empty < ripe.ahead
                && let Some(memory) = self.grow(now, &mut make)
            {
                self.add(memory, ripe.started);
            }
        }
        let block = self.blocks[i].as_mut()?;
        let again = start < block.used_to;
        block.used_to = block.used_to.max(start + len);
        Some((Piece { block: i, start, len }, block.memory.clone(), again))
    }

    fn grow(&mut self, now: u64, make: &mut impl FnMut() -> Option<B>) -> Option<B> {
        if now < self.retry_growth_at {
            return None;
        }
        let block = make();
        if block.is_none() {
            self.retry_growth_at = now.saturating_add(500);
        }
        block
    }

    fn add(&mut self, memory: B, made: u64) -> usize {
        let i = match self.blocks.iter().position(Option::is_none) {
            Some(i) => i,
            None => {
                self.blocks.push(None);
                self.blocks.len() - 1
            }
        };
        self.blocks[i] = Some(Block { memory, free: Ranges::new(BLOCK), used_to: 0, made, since: crate::host::now_ms() });
        i
    }

    fn give(&mut self, piece: Piece, now: u64) {
        self.resting_bytes += piece.len;
        self.resting.push_back((now + REST, piece));
    }

    /// Makes the pieces that rested long enough free, and lets go of empty
    /// blocks past [`SPARE`].
    fn rested(&mut self, now: u64) {
        self.reclaim(now, SPARES.load(Ordering::Relaxed), false);
    }

    fn reclaim(&mut self, now: u64, limit: usize, sweep: bool) {
        let mut any = false;
        while let Some(&(ready, piece)) = self.resting.front()
            && ready <= now
        {
            self.resting.pop_front();
            self.resting_bytes -= piece.len;
            if let Some(block) = self.blocks[piece.block].as_mut() {
                block.free.give(piece.start, piece.len);
                any |= block.free.whole(BLOCK);
            }
        }
        // (Without a piece given back too, once there is less room.)
        let most = limit.min(self.most);
        let previous = std::mem::replace(&mut self.spare, most);
        if sweep || any || most < previous {
            let mut spare = 0;
            for block in &mut self.blocks {
                if block.as_ref().is_some_and(|b| b.free.whole(BLOCK)) {
                    spare += 1;
                    if spare > most {
                        *block = None;
                    }
                }
            }
        }
    }

    fn blocks(&self) -> usize {
        self.blocks.iter().flatten().count()
    }

    /// What the blocks hold now, for [`stats`].
    fn census(&self) -> Census {
        let mut c = Census::default();
        for block in self.blocks.iter().flatten() {
            c.blocks += 1;
            c.empty += u64::from(block.free.whole(BLOCK));
            let mut free = 0;
            for &len in block.free.0.values() {
                free += len;
                c.ranges += 1;
                c.largest = c.largest.max(len);
                if len >= 1 << 20 {
                    c.wide += len;
                }
            }
            c.free += free;
            // (Pieces that rest count as taken: they are not free yet.)
            c.full[((BLOCK - free) * 4 / BLOCK).min(3) as usize] += 1;
        }
        c.resting = self.resting.iter().map(|(_, piece)| piece.len).sum();
        c
    }
}

/// A pool's blocks at one moment: how many there are and how many of them
/// are empty; the bytes free in them now, in how many ranges, the largest of
/// those, and the bytes in ranges of 1 MiB and more; the bytes of pieces
/// given back that rest; and the blocks by how full they are, in quarters.
#[derive(Default)]
struct Census {
    blocks: u64,
    empty: u64,
    free: u64,
    ranges: u64,
    largest: u64,
    wide: u64,
    resting: u64,
    full: [u64; 4],
}

impl Census {
    /// Counts `other`'s blocks (another pool's) in with these.
    fn add(&mut self, other: &Census) {
        self.blocks += other.blocks;
        self.empty += other.empty;
        self.free += other.free;
        self.ranges += other.ranges;
        self.largest = self.largest.max(other.largest);
        self.wide += other.wide;
        self.resting += other.resting;
        for (a, b) in self.full.iter_mut().zip(other.full) {
            *a += b;
        }
    }
}

/// A mapped upload buffer's memory.
#[derive(Clone)]
struct Upload(ID3D12Resource, *mut u8);
// SAFETY: the mapping is written by the owners of its pieces, each its own.
unsafe impl Send for Upload {}

static TEXTURES: Mutex<Pool<ID3D12Heap>> = Mutex::new(Pool::new(SPARE_KEPT));
/// The blocks of the textures placed at multiples of 4 KiB, while
/// [`small_apart`]: none of them shares a block with a texture at a 64 KiB
/// multiple.
static SMALL: Mutex<Pool<ID3D12Heap>> = Mutex::new(Pool::new(SPARE_KEPT));
static STAGING: Mutex<Pool<Upload>> = Mutex::new(Pool::new(STAGING_KEPT));

/// [`SMALL`]'s blocks as [`PLACED`] and [`card_block_fullness`] number them:
/// after every block [`TEXTURES`] can have.
const SMALL_BLOCKS: usize = 1 << 24;

/// Whether the textures placed at multiples of 4 KiB ([`small_placement`])
/// are cut from blocks of their own ([`SMALL`]), apart from those at 64 KiB
/// multiples (`LONGROAD_POOL_SMALL_APART=0`: one pool for both, as before).
/// Nothing changes without small placement: every texture lies at 64 KiB
/// multiples then.
///
/// Port of Darner 47ce3bf (tyr0nsur/Darner #151, 2026-12-04): a texture at
/// a 4 KiB multiple sharing a 64 KiB page of a block with one at a 64 KiB
/// multiple showed black walls there; with the two apart none did, and the
/// small placement kept about 2.4 GB less on the card while driving, with
/// twice as many textures held.
fn small_apart() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("LONGROAD_POOL_SMALL_APART").is_none_or(|v| v != "0"))
}

/// The card's pool for a texture at multiples of `align`, and whether it is
/// [`SMALL`] (`apart`: [`small_apart`]).
fn card_pool(align: u64, apart: bool) -> (&'static Mutex<Pool<ID3D12Heap>>, bool) {
    let small = apart && align < 64 << 10;
    (if small { &SMALL } else { &TEXTURES }, small)
}

fn lock<T>(m: &'static Mutex<T>) -> std::sync::MutexGuard<'static, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Bytes of the pieces textures hold now.
static HELD: AtomicU64 = AtomicU64::new(0);

/// `LONGROAD_TEXTURE_BLOCKS_PRIORITY=minimum|low|normal|high`: the residency
/// priority of each block of texture memory (unset: none is given, the
/// system's normal). Over the card's budget the system moves the lowest first
/// to the PC's memory, where the card still reads them (slower) instead of
/// what each frame writes. For textures shaders pick by index, which nothing
/// can let go without their slots showing nothing (black: a player's 16 GB
/// card at 4K, 2026-12-02; slot eviction took 1 of 27,135 idle-looking
/// textures under a capped budget): with a higher room line
/// (`LONGROAD_TEXTURE_ROOM_PERCENT`), new textures are made rather than
/// waiting, and the overflow lands in the PC's memory.
fn block_priority() -> Option<D3D12_RESIDENCY_PRIORITY> {
    static P: std::sync::OnceLock<Option<D3D12_RESIDENCY_PRIORITY>> = std::sync::OnceLock::new();
    *P.get_or_init(|| {
        let v = std::env::var("LONGROAD_TEXTURE_BLOCKS_PRIORITY").ok()?;
        let p = match v.trim() {
            "minimum" => D3D12_RESIDENCY_PRIORITY_MINIMUM,
            "low" => D3D12_RESIDENCY_PRIORITY_LOW,
            "normal" => D3D12_RESIDENCY_PRIORITY_NORMAL,
            "high" => D3D12_RESIDENCY_PRIORITY_HIGH,
            other => {
                tracing::warn!(value = other, "LONGROAD_TEXTURE_BLOCKS_PRIORITY: not minimum, low, normal or high; not set");
                return None;
            }
        };
        tracing::info!(priority = v.trim(), "texture blocks made with this residency priority (LONGROAD_TEXTURE_BLOCKS_PRIORITY)");
        Some(p)
    })
}

fn set_priority(device: &ID3D12Device, heap: &ID3D12Heap, priority: D3D12_RESIDENCY_PRIORITY) {
    let set = device.cast::<ID3D12Device1>().and_then(|d| {
        let pageable: ID3D12Pageable = heap.cast()?;
        // SAFETY: one live pageable object and its priority.
        unsafe { d.SetResidencyPriority(1, &Some(pageable), &priority) }
    });
    if let Err(e) = set {
        tracing::warn!(error = %e, "a block of texture memory: its residency priority not set");
    }
}

/// Bytes of the texture blocks no texture holds and no piece lies resting
/// in: the card's memory in use by us that new textures take first. Resting
/// pieces are not counted: they are free only once each has rested ([`REST`]),
/// and crediting them as room let the queue fill the card past its budget
/// while the holes they left could not be taken yet. (Port of foxhound
/// b90bb90c; `LONGROAD_ROOM_RESTING=1`: counted, as before.)
pub(crate) fn texture_room() -> u64 {
    static RESTING: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    let count_resting = *RESTING.get_or_init(|| std::env::var_os("LONGROAD_ROOM_RESTING").is_some_and(|v| v == "1"));
    // (Both card pools: HELD counts the pieces of either.)
    let (blocks, resting) = {
        let pool = lock(&TEXTURES);
        (pool.blocks(), pool.resting_bytes)
    };
    let (small_blocks, small_resting) = {
        let pool = lock(&SMALL);
        (pool.blocks(), pool.resting_bytes)
    };
    let room = ((blocks + small_blocks) as u64 * BLOCK).saturating_sub(HELD.load(Ordering::Relaxed));
    if count_resting { room } else { room.saturating_sub(resting + small_resting) }
}

/// For the memory line: blocks of textures (both card pools) and of staging
/// buffers, in MiB.
#[cfg(feature = "diagnostics")]
pub(crate) fn memory() -> [u64; 2] {
    let textures = lock(&TEXTURES).blocks() + lock(&SMALL).blocks();
    [textures as u64 * (BLOCK >> 20), lock(&STAGING).blocks() as u64 * (BLOCK >> 20)]
}

/// Whether the texture blocks are counted in the log every five seconds
/// (`LONGROAD_POOL_STATS=1`; off by default): how full the blocks are, how
/// their free bytes lie, the textures by the size of their pieces, and what
/// the small ones would hold at multiples of 4 KiB ([`small_placement`]),
/// which costs one more question of the host for each texture made.
///
/// What it showed on an RTX 4070 Laptop (8 GiB), Series S profile,
/// 2026-11-27, five minutes into a run with `LONGROAD_POOL_SMALL=0`: 57
/// blocks (3,648 MB) for 2,387 MB of textures, 1,260 MB of them free in 1,655
/// ranges, 25 blocks less than half full and none empty; 13,363 of 15,836
/// textures in pieces of 64 KiB, and 13,748 that would hold 222 MB at
/// multiples of 4 KiB where they held 907 MB.
fn stats_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("LONGROAD_POOL_STATS").is_some_and(|v| v == "1"))
}

/// The live textures by their piece's bytes (64 KiB and less, to 256 KiB, to
/// 1 MiB, to 4 MiB, more): how many, and the bytes.
static LIVE: [[AtomicU64; 2]; 5] = [const { [const { AtomicU64::new(0) }; 2] }; 5];
/// The live textures that could lie at multiples of 4 KiB and do not: how
/// many, the bytes their pieces hold, and the bytes they would hold there.
static SMALLER: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

fn class(len: u64) -> usize {
    match len {
        0..=0x1_0000 => 0,
        0x1_0001..=0x4_0000 => 1,
        0x4_0001..=0x10_0000 => 2,
        0x10_0001..=0x40_0000 => 3,
        _ => 4,
    }
}

/// A texture took `piece` (`made`) or gave it back; `small`: the bytes it
/// would hold at multiples of 4 KiB, 0 if it could not lie there or was not
/// asked ([`stats_on`]).
fn counted(piece: Piece, small: u64, made: bool) {
    let step = |counter: &AtomicU64, by: u64| {
        if made {
            counter.fetch_add(by, Ordering::Relaxed);
        } else {
            counter.fetch_sub(by, Ordering::Relaxed);
        }
    };
    let live = &LIVE[class(piece.len)];
    step(&live[0], 1);
    step(&live[1], piece.len);
    if small != 0 {
        step(&SMALLER[0], 1);
        step(&SMALLER[1], piece.len);
        step(&SMALLER[2], small);
    }
}

/// The log's line of [`stats_on`].
fn stats() {
    // Both card pools ([`SMALL`]'s blocks also counted on their own).
    let mut c = lock(&TEXTURES).census();
    let small = lock(&SMALL).census();
    c.add(&small);
    let live: [[u64; 2]; 5] = std::array::from_fn(|i| std::array::from_fn(|j| LIVE[i][j].load(Ordering::Relaxed)));
    let smaller: [u64; 3] = std::array::from_fn(|i| SMALLER[i].load(Ordering::Relaxed));
    let mb = |bytes: u64| bytes >> 20;
    tracing::info!(
        "texture blocks (LONGROAD_POOL_STATS=1): {} of them ({} MB; {} of them for small textures alone), {} MB held by {} textures, {} MB free now in {} ranges (the largest \
         {} KB; {} MB of it in ranges of 1 MiB and more), {} MB resting, {} blocks empty; blocks by how full: {} under a quarter, {} \
         under a half, {} under three quarters, {} above; textures by their piece: {} of 64 KiB ({} MB), {} to 256 KiB ({} MB), {} to \
         1 MiB ({} MB), {} to 4 MiB ({} MB), {} larger ({} MB); {} of them could lie at multiples of 4 KiB and would hold {} MB where \
         they hold {} MB",
        c.blocks,
        mb(c.blocks * BLOCK),
        small.blocks,
        mb(HELD.load(Ordering::Relaxed)),
        live.iter().map(|l| l[0]).sum::<u64>(),
        mb(c.free),
        c.ranges,
        c.largest >> 10,
        mb(c.wide),
        mb(c.resting),
        c.empty,
        c.full[0],
        c.full[1],
        c.full[2],
        c.full[3],
        live[0][0],
        mb(live[0][1]),
        live[1][0],
        mb(live[1][1]),
        live[2][0],
        mb(live[2][1]),
        live[3][0],
        mb(live[3][1]),
        live[4][0],
        mb(live[4][1]),
        smaller[0],
        mb(smaller[2]),
        mb(smaller[1]),
    );
}

/// Part of a block of mapped upload memory, back in the pool when dropped.
pub(crate) struct StagingPiece(Piece);

impl Drop for StagingPiece {
    fn drop(&mut self) {
        lock(&STAGING).give(self.0, now());
    }
}

/// `bytes` of upload memory, all zeros: the buffer it lies in, where in
/// that buffer, and its mapping. `None`: not pooled.
pub(crate) fn staging(host: &crate::host::Host, bytes: u64) -> Option<(StagingPiece, ID3D12Resource, u64, *mut u8)> {
    if !on() {
        return None;
    }
    // Copies from a buffer begin at multiples of 512.
    let bytes = bytes.next_multiple_of(512);
    let (piece, memory, again) = lock(&STAGING).take(bytes, 512, now(), || {
        // Only gate speculative bindless prefetch on staging-pool growth
        // headroom; table-bound textures and decoration bakes are sampled
        // immediately and would otherwise read uninitialized/reused VRAM.
        let speculative = crate::texture::PICKING.get().is_some() && !crate::texture::BAKING.get();
        if speculative && !crate::residency::allow_staging_growth(false) {
            return None;
        }
        let (buffer, data) = host.upload_buffer(BLOCK)?;
        crate::host::name(&buffer, || "staging of textures (a block)".into());
        Some(Upload(buffer, data))
    })?;
    let owned = StagingPiece(piece);
    // SAFETY: the piece lies in the block's mapping.
    let data = unsafe { memory.1.add(piece.start as usize) };
    if again {
        // What is not detiled into it (an unmapped texture) uploads zeros,
        // as from a buffer of its own.
        // SAFETY: the piece is ours alone.
        unsafe { std::ptr::write_bytes(data, 0, bytes as usize) };
    }
    Some((owned, memory.0, piece.start, data))
}

/// An object the host texture holds and releases when it goes: its piece
/// is free then.
#[repr(C)]
struct Reclaim {
    methods: &'static [*const (); 3],
    references: AtomicU32,
    piece: Piece,
    /// What [`counted`] was told of it.
    small: u64,
    /// Cut from a parked block (the PC's memory, [`park_on`]), not the card's.
    parked: bool,
    /// Cut from a block of [`SMALL`] (not parked).
    apart: bool,
    /// The texture's raw pointer, for [`PLACED`].
    raw: usize,
}

struct Methods([*const (); 3]);
// SAFETY: function addresses only.
unsafe impl Sync for Methods {}

static RECLAIM: Methods = Methods([query as *const (), add_ref as *const (), release as *const ()]);

unsafe extern "system" fn query(this: *mut c_void, iid: *const GUID, out: *mut *mut c_void) -> HRESULT {
    const E_NOINTERFACE: HRESULT = HRESULT(0x8000_4002_u32 as i32);
    // SAFETY: COM's arguments.
    unsafe {
        if out.is_null() {
            return HRESULT(0x8000_4003_u32 as i32);
        }
        if iid.as_ref().is_some_and(|iid| *iid == IUnknown::IID) {
            add_ref(this);
            *out = this;
            return HRESULT(0);
        }
        *out = std::ptr::null_mut();
    }
    E_NOINTERFACE
}

unsafe extern "system" fn add_ref(this: *mut c_void) -> u32 {
    // SAFETY: one of ours, alive while a reference to it is.
    unsafe { (*this.cast::<Reclaim>()).references.fetch_add(1, Ordering::Relaxed) + 1 }
}

unsafe extern "system" fn release(this: *mut c_void) -> u32 {
    // SAFETY: as above; the last reference frees the box it was made as.
    unsafe {
        let left = (*this.cast::<Reclaim>()).references.fetch_sub(1, Ordering::AcqRel) - 1;
        if left == 0 {
            let gone = Box::from_raw(this.cast::<Reclaim>());
            counted(gone.piece, gone.small, false);
            if gone.raw != 0 && park_on() {
                PLACED.lock().unwrap_or_else(|e| e.into_inner()).remove(&gone.raw);
            }
            if gone.parked {
                PARK[PARK_GONE].fetch_add(1, Ordering::Relaxed);
                PARK[PARK_GONE_BYTES].fetch_add(gone.piece.len, Ordering::Relaxed);
                lock(&PARKED).give(gone.piece, now());
            } else {
                HELD.fetch_sub(gone.piece.len, Ordering::Relaxed);
                lock(if gone.apart { &SMALL } else { &TEXTURES }).give(gone.piece, now());
            }
        }
        left
    }
}

/// Whether textures of 64 KiB and less are placed at multiples of 4 KiB in
/// their block, where the host allows it (as before; `LONGROAD_POOL_SMALL=0`:
/// at multiples of 64 KiB, as every other texture).
///
/// Ported from Belobug/VIctory-Belobug-AMD c278f0d, where 64 KiB multiples
/// are the default: the two device losses of the night of 2026-11-25 with
/// the pool in that fork's report (runs steps-ab2 and start-3) faulted in
/// the same kind of texture: 256x256, block-compressed, 7 levels, placed at
/// a 4 KiB multiple that is no 64 KiB one (offsets 0x406000 and 0x3fe6000 of
/// their blocks), never used before, read by the card the moment its slot
/// was made; the descriptor's base of both lies 0xa000 into the piece, on a
/// 64 KiB multiple, and its first level of 32 KiB from there ends 0x2000
/// past the piece. Why the card faulted there is not proven; textures at
/// 64 KiB multiples have none of that, for some memory (at most 60 KiB a
/// small texture).
fn small_placement() -> bool {
    #[cfg(feature = "diagnostics")]
    if let Some(on) = crate::ab::pick("LONGROAD_POOL_SMALL") {
        return on;
    }
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("LONGROAD_POOL_SMALL").is_none_or(|v| v != "0"))
}

/// Diagnostics: whether the card reads a pooled texture inside the piece it
/// was placed in. A block's address is taken as the lowest of its textures'
/// descriptor bases less their pieces' starts (a texture's first level may
/// lie past its piece's start, never before it); a texture whose first level
/// the card would read from past its piece's end is said loudly. (Ported
/// from Belobug/VIctory-Belobug-AMD c278f0d.)
#[cfg(feature = "diagnostics")]
fn where_the_card_reads(heap: &ID3D12Heap, texture: &ID3D12Resource, piece: Piece) {
    static BLOCKS: Mutex<Vec<(usize, u64)>> = Mutex::new(Vec::new());
    static SAID: AtomicU64 = AtomicU64::new(0);
    let Some(base) = crate::book::address(texture) else { return };
    let Some(seen) = base.checked_sub(piece.start) else { return };
    let raw = heap.as_raw() as usize;
    let block = {
        let mut blocks = BLOCKS.lock().unwrap_or_else(|e| e.into_inner());
        match blocks.iter_mut().find(|b| b.0 == raw) {
            Some(b) => {
                b.1 = b.1.min(seen);
                b.1
            }
            None => {
                if blocks.len() >= 4096 {
                    blocks.remove(0);
                }
                blocks.push((raw, seen));
                seen
            }
        }
    };
    let into = base - block - piece.start;
    // SAFETY: a live texture.
    let desc = unsafe { texture.GetDesc() };
    // The first level's bytes, as a copy would have them.
    let mut level = 0u64;
    if let Some(host) = crate::host::made_host() {
        // SAFETY: plain query of a valid description.
        unsafe { host.device.GetCopyableFootprints(&desc, 0, 1, 0, None, None, None, Some(&raw mut level)) };
    }
    if into + level > piece.len {
        let n = SAID.fetch_add(1, Ordering::Relaxed) + 1;
        if n <= 50 || n.is_power_of_two() {
            tracing::error!(
                times = n,
                base = format_args!("{base:#x}"),
                piece_start = format_args!("{:#x}", piece.start),
                piece_len = format_args!("{:#x}", piece.len),
                into = format_args!("{into:#x}"),
                first_level_bytes = format_args!("{level:#x}"),
                width = desc.Width,
                height = desc.Height,
                levels = desc.MipLevels,
                format = desc.Format.0,
                "POOL: the card reads a pooled texture's first level past the end of the piece it was placed in"
            );
        }
    }
    // Every placement offset and where the first level lies, a few of them.
    static SHOWN: AtomicU64 = AtomicU64::new(0);
    if into > 0 && SHOWN.fetch_add(1, Ordering::Relaxed) < 40 {
        tracing::info!(
            into = format_args!("{into:#x}"),
            piece_start = format_args!("{:#x}", piece.start),
            piece_len = format_args!("{:#x}", piece.len),
            width = desc.Width,
            height = desc.Height,
            levels = desc.MipLevels,
            format = desc.Format.0,
            alignment = desc.Alignment,
            "pool: a texture's first level lies past its piece's start"
        );
    }
}

/// Textures made in the last second ([`fresh`]), and when.
static RECENT: Mutex<VecDeque<(usize, u64)>> = Mutex::new(VecDeque::new());

/// Whether `texture` was made in a block in the last second.
pub(crate) fn fresh(texture: &ID3D12Resource) -> bool {
    let raw = texture.as_raw() as usize;
    let since = now().saturating_sub(1000);
    RECENT.lock().unwrap_or_else(|e| e.into_inner()).iter().rev().take_while(|r| r.1 >= since).any(|r| r.0 == raw)
}

fn made_now(texture: &ID3D12Resource) {
    let now = now();
    let raw = texture.as_raw() as usize;
    {
        let mut recent = RECENT.lock().unwrap_or_else(|e| e.into_inner());
        while recent.front().is_some_and(|r| r.1 + 1000 < now) {
            recent.pop_front();
        }
        recent.push_back((raw, now));
    }
    if !crate::descriptor::host::show_new_later() {
        return;
    }
    let begun = crate::host::submissions().0;
    NEWEST_BEGUN.fetch_max(begun, Ordering::Relaxed);
    let mut unseen = UNSEEN.lock().unwrap_or_else(|e| e.into_inner());
    let finished = crate::host::submissions().1;
    // Those every submission begun before them has left behind are no
    // one's concern any more (and a raw pointer may come again).
    unseen.retain(|_, b| *b > finished);
    unseen.insert(raw, begun);
}

/// Pooled textures made while submissions begun before them may still run:
/// the submissions begun when each was made (with
/// `crate::descriptor::host::show_new_later` only). Ported from
/// Belobug/VIctory-Belobug-AMD 4cd2d13.
static UNSEEN: std::sync::LazyLock<Mutex<std::collections::HashMap<usize, u64>>> = std::sync::LazyLock::new(Default::default);
/// The newest of those numbers (nothing to look up once it has finished).
static NEWEST_BEGUN: AtomicU64 = AtomicU64::new(0);

/// Whether a texture was made in a block while a submission begun before
/// it may still run ([`begun_before`]).
fn any_unseen() -> bool {
    NEWEST_BEGUN.load(Ordering::Relaxed) > crate::host::submissions().1
}

/// The submissions begun when `texture` was made in a block, if one of
/// those may still be on the card: lists already sent then must not find it
/// in a slot they read by index (`crate::descriptor::host::show_new_later`).
/// Every device loss with the pool in the report of
/// Belobug/VIctory-Belobug-AMD (runs n08, n11, n15, steps-ab2, start-3 and a
/// user's play-1125-2107) was a page fault at the first byte of a texture
/// made that very millisecond, its title slot changed "at once" while lists
/// sent before it read that slot by index.
pub(crate) fn begun_before(texture: &ID3D12Resource) -> Option<u64> {
    if !any_unseen() {
        return None;
    }
    let finished = crate::host::submissions().1;
    let raw = texture.as_raw() as usize;
    let unseen = UNSEEN.lock().unwrap_or_else(|e| e.into_inner());
    unseen.get(&raw).copied().filter(|&begun| begun > finished)
}

/// Makes `texture` give `piece` back when the last reference to it goes (to
/// the parked pool if `parked`, to [`SMALL`] if `apart`).
fn give_back_with(texture: &ID3D12Resource, piece: Piece, small: u64, parked: bool, apart: bool) {
    const KEY: GUID = GUID::from_u128(0x6f0e2f0c_5a59_4b1e_9a3f_7f4d2c9be713);
    let raw = texture.as_raw() as usize;
    let made = Box::into_raw(Box::new(Reclaim {
        methods: &RECLAIM.0,
        references: AtomicU32::new(1),
        piece,
        small,
        parked,
        apart,
        raw,
    }));
    // SAFETY: a COM object of ours with one reference, which this takes and
    // drops at the end; the texture takes its own.
    unsafe {
        let object = IUnknown::from_raw(made.cast());
        if texture.SetPrivateDataInterface(&KEY, &object).is_err() {
            // Never given back: the piece stays taken, nothing is reused
            // under a texture that may be alive.
            std::mem::forget(object);
            return;
        }
    }
    // (Taken out when the piece comes back: `release`.)
    if park_on() {
        let block = if apart { SMALL_BLOCKS + piece.block } else { piece.block };
        PLACED.lock().unwrap_or_else(|e| e.into_inner()).insert(raw, (parked, block));
    }
}

/// A texture of `desc` (no target, depth or unordered access) in a block;
/// `None`: not pooled, or the host refused.
///
/// # Safety
/// `desc` is a valid description.
pub(crate) unsafe fn texture(
    device: &ID3D12Device,
    desc: *const D3D12_RESOURCE_DESC,
    state: D3D12_RESOURCE_STATES,
) -> Option<ID3D12Resource> {
    if !on() {
        return None;
    }
    // Small textures lie at multiples of 4 KiB where the host allows it
    // (the top mip is 64 KiB at most) and [`small_placement`] says so: 64 KiB
    // each otherwise.
    // SAFETY: the caller's description.
    let mut d = unsafe { *desc };
    d.Alignment = if small_placement() { u64::from(D3D12_SMALL_RESOURCE_PLACEMENT_ALIGNMENT) } else { 0 };
    // SAFETY: plain queries.
    let mut info = unsafe { device.GetResourceAllocationInfo(0, &[d]) };
    if info.SizeInBytes == u64::MAX || info.Alignment != d.Alignment {
        d.Alignment = 0;
        info = unsafe { device.GetResourceAllocationInfo(0, &[d]) };
    }
    if info.SizeInBytes == u64::MAX {
        return None;
    }
    // For the census ([`stats_on`]): what its piece would be at multiples of
    // 4 KiB, if it does not lie at those and the host would have it there.
    let small = if stats_on() && info.Alignment > u64::from(D3D12_SMALL_RESOURCE_PLACEMENT_ALIGNMENT) {
        // SAFETY: the caller's description.
        let mut at = unsafe { *desc };
        at.Alignment = u64::from(D3D12_SMALL_RESOURCE_PLACEMENT_ALIGNMENT);
        // SAFETY: a plain query.
        let there = unsafe { device.GetResourceAllocationInfo(0, &[at]) };
        if there.SizeInBytes != u64::MAX && there.Alignment == at.Alignment { there.SizeInBytes } else { 0 }
    } else {
        0
    };
    let (len, align) = (info.SizeInBytes, info.Alignment.max(1));
    // With `LONGROAD_TEX_PARK=1` ([`park_on`]): a card block is made only
    // while the card has room ([`park_card_room`]); a texture that fits no
    // hole of the card's blocks then is parked, whole, in the PC's memory.
    // One the moves parked ([`parked_next`]) goes there at once.
    let park = park_on();
    let forced = park && PARK_NEXT.with(std::cell::Cell::get);
    let on_card = if forced {
        None
    } else {
        take_card(device, len, align)
    };
    #[cfg_attr(not(feature = "diagnostics"), allow(unused_variables))]
    let (piece, heap, again, parked, apart) = match on_card {
        Some((piece, heap, again, apart)) => {
            if park && !CARD_ROOM.load(Ordering::Relaxed) {
                PARK[PARK_HOLE_USED].fetch_add(1, Ordering::Relaxed);
            }
            (piece, heap, again, false, apart)
        }
        None if park => {
            let ripe = Ripe::now();
            let ripe = Ripe { ahead: ripe.ahead.min(PARK_AHEAD), ..ripe };
            let (piece, heap, again) = lock(&PARKED).take_ripe(len, align, now(), ripe, || {
                if !take_headroom(&PARK_SHARED_HEADROOM) {
                    PARK[PARK_SHARED_REFUSED].fetch_add(1, Ordering::Relaxed);
                    return None;
                }
                parked_heap(device)
            })?;
            (piece, heap, again, true, false)
        }
        None => return None,
    };
    let mut made: Option<ID3D12Resource> = None;
    // SAFETY: the piece is no one else's; the heap lives while a piece of
    // it is taken.
    let result = unsafe { device.CreatePlacedResource(&heap, piece.start, &d, state, None, &mut made) };
    match (result, made) {
        (Ok(()), Some(made)) => {
            if parked {
                PARK[PARK_MADE].fetch_add(1, Ordering::Relaxed);
                PARK[PARK_MADE_BYTES].fetch_add(piece.len, Ordering::Relaxed);
            } else {
                HELD.fetch_add(piece.len, Ordering::Relaxed);
            }
            counted(piece, small, true);
            give_back_with(&made, piece, small, parked, apart);
            made_now(&made);
            #[cfg(feature = "diagnostics")]
            if !parked {
                crate::book::made(&made, || "a texture in a block".into());
                where_the_card_reads(&heap, &made, piece);
                crate::book::block(&heap, &made, piece.start, BLOCK);
                crate::book::note(made.as_raw() as usize, || {
                    let pool = if apart { &SMALL } else { &TEXTURES };
                    let block = lock(pool).blocks.get(piece.block).and_then(Option::as_ref).map(|b| (b.made, b.since));
                    let (submission, since) = block.unwrap_or_default();
                    format!(
                        "; piece {:#x}+{:#x} of block {} {:#x} made {:.1} s before it at submission {submission}, used before: {again}, made at submissions {:?}",
                        piece.start,
                        piece.len,
                        piece.block,
                        heap.as_raw() as usize,
                        now().saturating_sub(since) as f64 / 1e3,
                        crate::host::submissions()
                    )
                });
            }
            Some(made)
        }
        _ => {
            lock(if parked {
                &PARKED
            } else if apart {
                &SMALL
            } else {
                &TEXTURES
            })
            .give(piece, now());
            None
        }
    }
}

/// A piece of the card's texture blocks for `len` bytes at a multiple of
/// `align`, its block, whether that part was used before, and whether the
/// block is [`SMALL`]'s ([`card_pool`]); a new block only while
/// [`card_block_allowed`].
fn take_card(device: &ID3D12Device, len: u64, align: u64) -> Option<(Piece, ID3D12Heap, bool, bool)> {
    let (pool, apart) = card_pool(align, small_apart());
    let (piece, heap, again) = lock(pool).take_ripe(len, align, now(), Ripe::now(), || {
        if park_on() && !card_block_allowed() {
            PARK[PARK_CARD_REFUSED].fetch_add(1, Ordering::Relaxed);
            return None;
        }
        let desc = D3D12_HEAP_DESC {
            SizeInBytes: BLOCK,
            Properties: D3D12_HEAP_PROPERTIES { Type: D3D12_HEAP_TYPE_DEFAULT, ..Default::default() },
            Alignment: 0,
            Flags: D3D12_HEAP_FLAG_ALLOW_ONLY_NON_RT_DS_TEXTURES | crate::host::not_resident(),
        };
        let mut heap: Option<ID3D12Heap> = None;
        // SAFETY: plain creation.
        if let Err(e) = unsafe { device.CreateHeap(&desc, &mut heap) } {
            crate::residency::allocation_error(&e);
            tracing::warn!(error = %e, "no block of texture memory");
        }
        if let Some(h) = &heap
            && let Err(e) = crate::host::resident(device, h).and_then(|()| crate::host::mapped(device))
        {
            tracing::warn!(error = %e, "a block of texture memory is not resident");
            return None;
        }
        if let (Some(h), Some(priority)) = (&heap, block_priority()) {
            set_priority(device, h, priority);
        }
        heap
    })?;
    Some((piece, heap, again, apart))
}

// Parked textures (`LONGROAD_TEX_PARK`; off by default). Ported from
// TrustNo1/Darner 60c766d0 (trustno1-coder, GPL-3.0), its `DARNER_TEX_PARK`.

/// Whether host copies of title textures the card has no room for are made
/// whole in the PC's memory ("parked") instead of waiting, and texture
/// blocks on the card grow only while the card has room
/// (`LONGROAD_TEX_PARK=1`; `=2` also moves copies between the two:
/// `crate::resource`'s `park`).
///
/// Why: a texture that waits for room shows the gray stand-in (black before
/// it) for as long as the card is full, and a full card is the rule at 4K on
/// 16 GB and less (a player's 16 GB card, 2026-12-02: no room line or block
/// priority helped; slot eviction cannot take a texture shaders pick by
/// index). Parked, a texture is whole from the first frame it is shown: the
/// shaders read it over the bus, slower, never wrong. The parked blocks are
/// the PC's memory ([`parked_heap`]: `D3D12_HEAP_TYPE_CUSTOM`,
/// `MEMORY_POOL_L0`, no CPU access), which a discrete card's shaders sample
/// from like its own.
///
/// `LONGROAD_TEX_PARK=auto` ([`park_auto`]): as `=2` on a card with at most
/// `LONGROAD_TEX_PARK_AUTO_GB` (12) GB of its own memory, off on a bigger one.
pub(crate) fn park_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if let Some(&on) = ON.get() {
        return on;
    }
    // `auto`: decided once the host knows its card; off until then.
    let own = if park_auto() {
        let Some(own) = crate::host::host().and_then(|host| host.card_own_memory()) else {
            return false;
        };
        Some(own)
    } else {
        None
    };
    *ON.get_or_init(|| {
        let asked = match own {
            Some(own) => {
                // (A 12 GB card has some 12,280 MiB of its own.)
                let small = own <= park_auto_most() + (512 << 20);
                tracing::info!(
                    card_mb = own >> 20,
                    most_gb = park_auto_most() >> 30,
                    on = small,
                    "texture park (LONGROAD_TEX_PARK=auto): on, with its moves, only on a card with at most that much memory of its own"
                );
                small
            }
            None => crate::switch::on("LONGROAD_TEX_PARK"),
        };
        let on = on() && asked;
        if on {
            tracing::info!(
                "texture park (LONGROAD_TEX_PARK): a texture the card has no room for is made whole in the PC's memory instead of \
                 waiting; texture blocks on the card are made only while the card has room"
            );
        }
        on
    })
}

/// Whether the park is asked for by the card's memory (`LONGROAD_TEX_PARK=auto`): on a card of
/// at most [`park_auto_most`] the park and its moves are on, on a bigger one off. The park costs
/// the PC 1.5-2 GB of memory (park batches 1 and 2, 2026-12-03), and on a card with room it
/// mostly only costs that: the Lab's RAM figure is longroad's weakest (35+ GB against Darner's
/// 21, 2026-12-03), while 8 and 12 GB cards are the ones that run out of video memory (2 of 3
/// each on the Lab, against 1 of 9 16 GB cards).
pub(crate) fn park_auto() -> bool {
    static AUTO: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *AUTO.get_or_init(|| std::env::var("LONGROAD_TEX_PARK").is_ok_and(|v| v.trim().eq_ignore_ascii_case("auto")))
}

/// [`park_auto`]'s biggest card, in bytes (`LONGROAD_TEX_PARK_AUTO_GB`; 12).
fn park_auto_most() -> u64 {
    static MOST: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    *MOST.get_or_init(|| {
        let gb = std::env::var("LONGROAD_TEX_PARK_AUTO_GB").ok().and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(12);
        gb << 30
    })
}

/// Empty parked blocks kept.
const PARK_SPARE: usize = 1;
/// Parked blocks made ahead at most ([`Ripe`]).
const PARK_AHEAD: usize = 1;

static PARKED: Mutex<Pool<ID3D12Heap>> = Mutex::new(Pool::new(PARK_SPARE));

/// Whether a card block may be made for a texture now: set by each texture
/// pass ([`park_card_room`]).
static CARD_ROOM: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);
/// The card's bytes texture blocks may still take before the next texture
/// pass weighs the card again: each block made takes [`BLOCK`] of it (the
/// system's figure lags the blocks made).
static CARD_HEADROOM: AtomicU64 = AtomicU64::new(u64::MAX);
/// The same of parked blocks, under the PC's memory shared with the card
/// and the PC's own ([`refresh_park_shared_room`]).
static PARK_SHARED_HEADROOM: AtomicU64 = AtomicU64::new(u64::MAX);

std::thread_local! {
    /// The next texture this thread makes in a block is parked ([`parked_next`]).
    static PARK_NEXT: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Runs `f` with the textures it makes in blocks parked (the moves: a copy
/// parked is made again in the PC's memory).
pub(crate) fn parked_next<T>(f: impl FnOnce() -> T) -> T {
    let was = PARK_NEXT.with(|p| p.replace(true));
    let out = f();
    PARK_NEXT.with(|p| p.set(was));
    out
}

/// Counters of [`park_on`] since the start, by the indices below.
pub(crate) static PARK: [AtomicU64; 8] = [const { AtomicU64::new(0) }; 8];
/// Textures parked (made in the PC's memory), and their pieces' bytes.
pub(crate) const PARK_MADE: usize = 0;
pub(crate) const PARK_MADE_BYTES: usize = 1;
/// Parked textures gone, and their pieces' bytes.
pub(crate) const PARK_GONE: usize = 2;
pub(crate) const PARK_GONE_BYTES: usize = 3;
/// Card blocks not made for want of room.
pub(crate) const PARK_CARD_REFUSED: usize = 4;
/// Parked blocks made.
pub(crate) const PARK_BLOCKS_MADE: usize = 5;
/// Textures placed on the card in a hole while card blocks could not grow.
pub(crate) const PARK_HOLE_USED: usize = 6;
/// Parked blocks not made: the PC's memory was at its ceiling.
pub(crate) const PARK_SHARED_REFUSED: usize = 7;

/// Parked textures now: how many, and their pieces' bytes.
pub(crate) fn parked_now() -> [u64; 2] {
    let n = |i: usize| PARK[i].load(Ordering::Relaxed);
    [n(PARK_MADE).saturating_sub(n(PARK_GONE)), n(PARK_MADE_BYTES).saturating_sub(n(PARK_GONE_BYTES))]
}

/// The parked blocks and the bytes free in them.
pub(crate) fn parked_blocks() -> [u64; 2] {
    let p = lock(&PARKED);
    let free = p.blocks.iter().flatten().map(|b| b.free.0.values().sum::<u64>()).sum();
    [p.blocks() as u64, free]
}

/// Textures cut from blocks, by raw pointer, while [`park_on`]: whether
/// parked, and the block. Taken out when the piece comes back.
static PLACED: std::sync::LazyLock<Mutex<std::collections::HashMap<usize, (bool, usize)>>> =
    std::sync::LazyLock::new(Default::default);

/// Whether `texture` is parked; `None`: not cut from a block (or the park is off).
pub(crate) fn is_parked(texture: &ID3D12Resource) -> Option<bool> {
    let raw = texture.as_raw() as usize;
    PLACED.lock().unwrap_or_else(|e| e.into_inner()).get(&raw).map(|&(parked, _)| parked)
}

/// The card block `texture` is cut from.
pub(crate) fn block_of(texture: &ID3D12Resource) -> Option<usize> {
    let raw = texture.as_raw() as usize;
    match PLACED.lock().unwrap_or_else(|e| e.into_inner()).get(&raw) {
        Some(&(false, block)) => Some(block),
        _ => None,
    }
}

/// Of each card texture block, the thousandths of it held (pieces resting
/// count as held).
pub(crate) fn card_block_fullness() -> std::collections::HashMap<usize, u64> {
    // [`SMALL`]'s blocks numbered from [`SMALL_BLOCKS`], as [`PLACED`] has them.
    let mut out = std::collections::HashMap::new();
    for (pool, first) in [(&TEXTURES, 0), (&SMALL, SMALL_BLOCKS)] {
        let p = lock(pool);
        out.extend(p.blocks.iter().enumerate().filter_map(|(i, b)| {
            let free: u64 = b.as_ref()?.free.0.values().sum();
            Some((first + i, BLOCK.saturating_sub(free) * 1000 / BLOCK))
        }));
    }
    out
}

/// Takes a block's bytes from `headroom` if it has them.
fn take_headroom(headroom: &AtomicU64) -> bool {
    headroom
        .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |left| match left {
            u64::MAX => Some(u64::MAX),
            left if left >= BLOCK => Some(left - BLOCK),
            _ => None,
        })
        .is_ok()
}

/// Whether a card block may be made now ([`park_on`]).
fn card_block_allowed() -> bool {
    CARD_ROOM.load(Ordering::Relaxed) && take_headroom(&CARD_HEADROOM)
}

/// The bytes texture blocks may take for a pass that found `room`, with the
/// card's use as the texture queue weighs it and its line (`weighed`).
fn card_headroom(room: bool, weighed: Option<(u64, u64)>) -> u64 {
    match weighed {
        _ if !room => 0,
        None => u64::MAX,
        Some((used, line)) => line.saturating_sub(used),
    }
}

/// The texture pass's word on card blocks (`crate::resource::room` and its
/// terms) and on parked blocks ([`refresh_park_shared_room`]).
pub(crate) fn park_card_room(room: bool, memory: Option<[u64; 4]>) {
    if !park_on() {
        return;
    }
    let headroom = card_headroom(room, crate::resource::room_weighed(memory));
    CARD_ROOM.store(room && headroom >= BLOCK, Ordering::Relaxed);
    CARD_HEADROOM.store(headroom, Ordering::Relaxed);
    refresh_park_shared_room(memory);
}

/// Bounds of the PC's memory shared with the card kept free under its
/// budget (`non_local`) when parked blocks stop growing: a quarter of the
/// budget, 1.5 to 3 GiB (half of a small budget at most), for the driver,
/// command allocators and staging buffers (Darner's).
const PARK_SHARED_KEEP_MIN: u64 = 1536 << 20;
const PARK_SHARED_KEEP_MAX: u64 = 3072 << 20;
/// No parked block is made with less of the PC's memory free than this, or
/// less commit (`LONGROAD_TEX_PARK_PHYS_FLOOR_MB`,
/// `LONGROAD_TEX_PARK_COMMIT_FLOOR_MB`).
const PARK_PHYS_FLOOR_MB: u64 = 1024;
const PARK_COMMIT_FLOOR_MB: u64 = 2048;

fn park_shared_keep_free(shared_budget: u64) -> u64 {
    (shared_budget / 4).clamp(PARK_SHARED_KEEP_MIN, PARK_SHARED_KEEP_MAX).min(shared_budget / 2)
}

/// Bytes new parked blocks may take with the card's `memory` (DXGI's
/// figures), the PC's free memory and commit and their floors, and with
/// the commit critical or not.
fn park_shared_headroom(
    memory: Option<[u64; 4]>,
    phys_free: Option<u64>,
    phys_floor: u64,
    commit_free: Option<u64>,
    commit_floor: u64,
    critical: bool,
) -> u64 {
    if critical
        || phys_free.is_some_and(|free| free < phys_floor)
        || commit_free.is_some_and(|free| free < commit_floor)
    {
        return 0;
    }
    match memory {
        Some([_, _, shared_budget, shared_used]) if shared_budget > 0 => {
            shared_budget.saturating_sub(park_shared_keep_free(shared_budget)).saturating_sub(shared_used)
        }
        _ => u64::MAX,
    }
}

fn refresh_park_shared_room(memory: Option<[u64; 4]>) {
    static FLOORS: std::sync::OnceLock<(u64, u64)> = std::sync::OnceLock::new();
    let &(phys_floor, commit_floor) = FLOORS.get_or_init(|| {
        let mb = |name: &str, default: u64| {
            std::env::var(name).ok().and_then(|v| v.trim().parse::<u64>().ok()).unwrap_or(default) << 20
        };
        (mb("LONGROAD_TEX_PARK_PHYS_FLOOR_MB", PARK_PHYS_FLOOR_MB), mb("LONGROAD_TEX_PARK_COMMIT_FLOOR_MB", PARK_COMMIT_FLOOR_MB))
    });
    let status = crate::residency::memory_status();
    let headroom = park_shared_headroom(
        memory,
        status.map(|s| s.ullAvailPhys),
        phys_floor,
        status.map(|s| s.ullAvailPageFile),
        commit_floor,
        crate::residency::critical_commit(),
    );
    PARK_SHARED_HEADROOM.store(headroom, Ordering::Relaxed);
}

/// Whether a texture of `bytes` can be made whole now: a card block or a
/// parked block may still be made, or a hole of either takes it.
pub(crate) fn park_has_room(bytes: u64) -> bool {
    if CARD_ROOM.load(Ordering::Relaxed) && CARD_HEADROOM.load(Ordering::Relaxed) >= BLOCK {
        return true;
    }
    if PARK_SHARED_HEADROOM.load(Ordering::Relaxed) >= BLOCK {
        return true;
    }
    let need = bytes.max(if small_placement() { 4096 } else { 64 << 10 });
    let hole = |pool: &'static Mutex<Pool<ID3D12Heap>>| {
        lock(pool).blocks.iter().flatten().any(|b| b.free.0.values().any(|&len| len >= need))
    };
    // (Only a texture of 64 KiB and less can lie at a 4 KiB multiple, in
    // [`SMALL`]'s blocks.)
    hole(&PARKED) || hole(&TEXTURES) || (bytes <= 64 << 10 && hole(&SMALL))
}

/// Whether the card is over the park's target ([`park_card_target`]), and
/// by how many bytes, as the texture queue weighs its use.
pub(crate) fn park_card_over(memory: Option<[u64; 4]>) -> Option<(u64, u64)> {
    let (used, line) = crate::resource::room_weighed(memory)?;
    Some((used, park_card_target(line)))
}

/// The card's use the moves keep it at or under: the texture queue's line
/// (`crate::resource::room_line`, less what it keeps for buffers and
/// targets), or `LONGROAD_TEX_PARK_CARD_MB`.
pub(crate) fn park_card_target(line: u64) -> u64 {
    static GIVEN: std::sync::OnceLock<Option<u64>> = std::sync::OnceLock::new();
    let given = *GIVEN.get_or_init(|| {
        std::env::var("LONGROAD_TEX_PARK_CARD_MB").ok().and_then(|v| v.trim().parse::<u64>().ok()).filter(|&mb| mb > 0)
    });
    given.map_or(line, |mb| mb.max(1024) << 20)
}

/// Whether new parked blocks may still be made.
pub(crate) fn park_shared_room() -> bool {
    PARK_SHARED_HEADROOM.load(Ordering::Relaxed) >= BLOCK
}

/// The heap properties of parked blocks: the PC's memory, which the CPU
/// does not map (a texture of the card's own layout lies there).
fn parked_properties() -> D3D12_HEAP_PROPERTIES {
    D3D12_HEAP_PROPERTIES {
        Type: D3D12_HEAP_TYPE_CUSTOM,
        CPUPageProperty: D3D12_CPU_PAGE_PROPERTY_NOT_AVAILABLE,
        MemoryPoolPreference: D3D12_MEMORY_POOL_L0,
        CreationNodeMask: 0,
        VisibleNodeMask: 0,
    }
}

/// A block of the PC's memory for parked textures.
fn parked_heap(device: &ID3D12Device) -> Option<ID3D12Heap> {
    let desc = D3D12_HEAP_DESC {
        SizeInBytes: BLOCK,
        Properties: parked_properties(),
        Alignment: 0,
        Flags: D3D12_HEAP_FLAG_ALLOW_ONLY_NON_RT_DS_TEXTURES | crate::host::not_resident(),
    };
    let mut heap: Option<ID3D12Heap> = None;
    // SAFETY: plain creation.
    if let Err(e) = unsafe { device.CreateHeap(&desc, &mut heap) } {
        crate::residency::allocation_error(&e);
        static SAID: AtomicU64 = AtomicU64::new(0);
        if SAID.fetch_add(1, Ordering::Relaxed) < 5 {
            tracing::warn!(error = %e, "no block of the PC's memory for parked textures");
        }
    }
    if let Some(h) = &heap
        && let Err(e) = crate::host::resident(device, h).and_then(|()| crate::host::mapped(device))
    {
        tracing::warn!(error = %e, "a block of parked textures is not resident");
        return None;
    }
    if heap.is_some() {
        let n = PARK[PARK_BLOCKS_MADE].fetch_add(1, Ordering::Relaxed) + 1;
        if n == 1 {
            tracing::info!("texture park: the first block of the PC's memory for textures the card has no room for");
        }
    }
    heap
}

/// The park's line for the log every five seconds.
pub(crate) fn park_line() -> Option<String> {
    if !park_on() {
        return None;
    }
    let n = |i: usize| PARK[i].load(Ordering::Relaxed);
    let [now, bytes] = parked_now();
    let [blocks, free] = parked_blocks();
    Some(format!(
        "texture park (LONGROAD_TEX_PARK), now: {now} textures parked in the PC's memory ({} MB) in {blocks} blocks ({} MB free \
         in them); since the start: {} parked ({} MB), {} gone again, {} card blocks not made for want of room, {} placed in a \
         card hole meanwhile, {} parked blocks not made for want of the PC's memory; card room: {}, shared headroom {} MB",
        bytes >> 20,
        free >> 20,
        n(PARK_MADE),
        n(PARK_MADE_BYTES) >> 20,
        n(PARK_GONE),
        n(PARK_CARD_REFUSED),
        n(PARK_HOLE_USED),
        n(PARK_SHARED_REFUSED),
        if CARD_ROOM.load(Ordering::Relaxed) { "yes" } else { "no" },
        match PARK_SHARED_HEADROOM.load(Ordering::Relaxed) {
            u64::MAX => "unknown".to_string(),
            h => (h >> 20).to_string(),
        }
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Textures at 4 KiB multiples go to blocks of their own while apart,
    /// every other texture (and every one without apart) to the others.
    #[test]
    fn small_textures_are_cut_from_blocks_of_their_own() {
        let small = |align: u64, apart: bool| card_pool(align, apart).1;
        assert!(small(4096, true));
        assert!(!small(64 << 10, true));
        assert!(!small(4 << 20, true));
        assert!(!small(4096, false));
        assert!(std::ptr::eq(card_pool(4096, true).0, &SMALL));
        assert!(std::ptr::eq(card_pool(64 << 10, true).0, &TEXTURES));
        assert!(std::ptr::eq(card_pool(4096, false).0, &TEXTURES));
    }

    /// Two pools' censuses add up, the largest range the larger of the two.
    #[test]
    fn censuses_of_two_pools_add_up() {
        let mut a = Census { blocks: 2, empty: 1, free: 10, ranges: 3, largest: 6, wide: 0, resting: 1, full: [1, 0, 1, 0] };
        let b = Census { blocks: 1, empty: 0, free: 4, ranges: 1, largest: 4, wide: 2, resting: 0, full: [0, 0, 0, 1] };
        a.add(&b);
        assert_eq!((a.blocks, a.empty, a.free, a.ranges, a.largest, a.wide, a.resting), (3, 1, 14, 4, 6, 2, 1));
        assert_eq!(a.full, [1, 0, 1, 1]);
    }

    #[test]
    fn ranges_are_cut_aligned_and_join_again() {
        let mut r = Ranges::new(1024);
        assert_eq!(r.take(100, 64), Some(0));
        assert_eq!(r.take(100, 64), Some(128));
        assert_eq!(r.take(28, 4), Some(100));
        assert_eq!(r.take(2000, 4), None);
        r.give(128, 100);
        r.give(0, 100);
        assert!(!r.whole(1024));
        r.give(100, 28);
        assert!(r.whole(1024));
    }

    #[test]
    fn the_census_counts_what_is_free_resting_and_how_full_blocks_are() {
        let mut pool: Pool<u32> = Pool::new(2);
        let (kept, ..) = pool.take(BLOCK / 2, 64 << 10, 0, || Some(1)).unwrap();
        let (given, ..) = pool.take(1 << 20, 64 << 10, 0, || Some(1)).unwrap();
        assert_eq!((kept.start, given.start), (0, BLOCK / 2));
        let c = pool.census();
        assert_eq!((c.blocks, c.empty, c.ranges, c.resting), (1, 0, 1, 0));
        assert_eq!(c.free, BLOCK / 2 - (1 << 20));
        assert_eq!(c.full, [0, 0, 1, 0]);
        // A piece given back rests: neither held nor free.
        pool.give(given, 0);
        let c = pool.census();
        assert_eq!((c.resting, c.free, c.full), (1 << 20, BLOCK / 2 - (1 << 20), [0, 0, 1, 0]));
        pool.reclaim(REST, 2, false);
        let c = pool.census();
        assert_eq!((c.resting, c.free, c.ranges, c.largest, c.wide), (0, BLOCK / 2, 1, BLOCK / 2, BLOCK / 2));
        assert_eq!(c.full, [0, 0, 1, 0]);
    }

    #[test]
    fn textures_are_counted_by_their_piece() {
        assert_eq!([0x1_0000, 0x1_0001, 0x4_0000, 0x10_0000, 0x40_0000, 0x40_0001].map(class), [0, 1, 1, 2, 3, 4]);
    }

    /// A small piece takes the tightest hole, not the lowest range that fits
    /// (foxhound b90bb90c's test).
    #[test]
    fn a_small_piece_takes_the_tightest_hole() {
        let mut r = Ranges::new(4096);
        assert_eq!(r.take(2048, 1), Some(0));
        assert_eq!(r.take(256, 1), Some(2048));
        assert_eq!(r.take(1536, 1), Some(2304));
        r.give(0, 2048);
        // Free: the big [0, 2048) and the exact hole [3840, 4096).
        assert_eq!(r.take(256, 1), Some(3840));
        assert_eq!(r.take(2048, 1), Some(0));
        // A tie goes to the lowest.
        let mut t = Ranges::new(1024);
        for _ in 0..3 {
            t.take(256, 1);
        }
        t.give(0, 256);
        t.give(512, 256);
        assert_eq!(t.take(128, 1), Some(0));
    }

    /// Pieces resting are not room: they are free only once each has rested.
    #[test]
    fn resting_pieces_are_counted_until_they_have_rested() {
        let mut pool: Pool<u32> = Pool::new(SPARE);
        let (p, _, _) = pool.take(BLOCK / 4, 1, 0, || Some(1)).unwrap();
        assert_eq!(pool.resting_bytes, 0);
        pool.give(p, 0);
        assert_eq!(pool.resting_bytes, BLOCK / 4);
        pool.reclaim(REST - 1, SPARE, false);
        assert_eq!(pool.resting_bytes, BLOCK / 4);
        pool.reclaim(REST, SPARE, false);
        assert_eq!(pool.resting_bytes, 0);
    }

    #[test]
    fn empty_blocks_stay_while_the_card_has_room() {
        assert_eq!(spares(Some([100, 84, 0, 0]), true), SPARE_KEPT);
        assert_eq!(spares(Some([100, 85, 0, 0]), true), SPARE);
        assert_eq!(spares(Some([100, 10, 0, 0]), false), SPARE);
        assert_eq!(spares(None, true), SPARE);
    }

    #[test]
    fn a_failed_block_is_not_retried_for_each_small_upload() {
        let mut pool: Pool<u32> = Pool::new(2);
        let calls = std::cell::Cell::new(0);
        let refuse = || { calls.set(calls.get() + 1); None };
        for size in [704008, 179720, 179720, 24080, 48648, 524288, 89616, 351760] {
            assert!(pool.take(size, 512, 12, refuse).is_none());
        }
        assert_eq!(calls.get(), 1);
        assert!(pool.take(24080, 512, 1012, || Some(1)).is_some());
    }

    #[test]
    fn budget_tick_reclaims_idle_blocks_without_reusing_live_or_resting_pieces() {
        let mut pool = Pool::new(STAGING_KEPT);
        let (held, _, _) = pool.take(BLOCK / 2, 1, 0, || Some(1)).unwrap();
        let (resting, _, _) = pool.take(BLOCK / 2, 1, 0, || Some(2)).unwrap();
        pool.give(resting, 0);
        for i in 0..12 {
            pool.add(i, 0);
        }
        pool.reclaim(0, SPARE_KEPT, true);
        assert_eq!(pool.blocks(), STAGING_KEPT + 1);
        pool.reclaim(REST - 1, SPARE, true);
        assert_eq!(pool.blocks(), SPARE + 1);
        assert_eq!(pool.resting.len(), 1);
        pool.reclaim(REST, 0, true);
        assert_eq!(pool.blocks(), 1);
        assert!(pool.resting.is_empty());
        pool.give(held, REST);
        pool.reclaim(2 * REST, 0, true);
        assert_eq!(pool.blocks(), 0);
    }

    #[test]
    fn pieces_never_overlap_and_rest_before_they_are_used_again() {
        let mut pool: Pool<u32> = Pool::new(SPARE);
        let made = std::cell::Cell::new(0);
        let make = || {
            made.set(made.get() + 1);
            Some(made.get())
        };
        let mut taken: Vec<Piece> = Vec::new();
        for i in 0..500u64 {
            let (p, _, again) = pool.take(65536 * (1 + i % 7), 65536, 0, make).unwrap();
            assert!(!again);
            assert!(taken.iter().all(|q| q.block != p.block || p.start + p.len <= q.start || q.start + q.len <= p.start));
            taken.push(p);
        }
        let blocks = pool.blocks();
        assert!(blocks >= 2);
        // Given back at 10: not used again before 10 + REST.
        let first = taken[0];
        pool.give(first, 10);
        let (p, _, _) = pool.take(first.len, 65536, 10 + REST - 1, make).unwrap();
        assert_ne!((p.block, p.start), (first.block, first.start));
        let (q, _, again) = pool.take(first.len, 65536, 10 + REST, make).unwrap();
        assert_eq!((q.block, q.start, again), (first.block, first.start, true));
        // Everything back: the empty blocks past the spare ones go.
        for p in taken.drain(1..).chain([p, q]) {
            pool.give(p, 20);
        }
        pool.rested(20 + REST);
        assert_eq!(pool.blocks(), blocks.min(SPARE));
        // Too big for a block, and a block that cannot be made.
        assert!(pool.take(BLOCK, 65536, 30, make).is_none());
        let mut none: Pool<u32> = Pool::new(SPARE);
        assert!(none.take(65536, 65536, 0, || None).is_none());
    }

    #[test]
    fn pieces_come_from_blocks_older_than_the_lists_that_run() {
        let mut pool: Pool<u64> = Pool::new(SPARE_KEPT);
        let made = std::cell::Cell::new(0);
        let make = || {
            made.set(made.get() + 1);
            Some(made.get())
        };
        let at = |started, finished| Ripe { started, finished, ahead: 2 };
        let take = |pool: &mut Pool<u64>, ripe| pool.take_ripe(BLOCK / 2, 65536, 0, ripe, make).unwrap().1;
        // Nothing runs: at once, and two are made ahead, one a time.
        assert_eq!(take(&mut pool, at(0, 0)), 1);
        assert_eq!(made.get(), 2);
        assert_eq!(take(&mut pool, at(0, 0)), 1);
        assert_eq!(made.get(), 3);
        // 4 is made while submission 5 runs.
        assert_eq!(take(&mut pool, at(5, 4)), 2);
        assert_eq!(made.get(), 4);
        assert_eq!(take(&mut pool, at(5, 4)), 2);
        assert_eq!(take(&mut pool, at(6, 4)), 3);
        assert_eq!(take(&mut pool, at(6, 4)), 3);
        // None is ripe: the oldest; it is ripe once 5 has finished.
        assert_eq!(take(&mut pool, at(7, 4)), 4);
        assert_eq!(take(&mut pool, at(7, 5)), 4);
        // A whole block's worth too.
        assert_eq!(pool.take_ripe(BLOCK, 65536, 0, at(8, 7), make).unwrap().1, 5);
        // Off: the first with room, whatever its age, none ahead.
        let n = made.get();
        assert_eq!(pool.take(BLOCK / 2, 65536, 0, make).unwrap().1, 6);
        assert_eq!(made.get(), n);
        assert!(pool.take(BLOCK, 65536, 0, make).is_none());
    }

    /// A pooled texture's piece comes back when its last reference goes, not
    /// before; its staging piece begins as zeros.
    #[test]
    fn a_texture_gives_its_piece_back_when_it_goes() {
        let Some(host) = crate::host::host() else { return };
        let desc = D3D12_RESOURCE_DESC {
            Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
            Width: 256,
            Height: 256,
            DepthOrArraySize: 1,
            MipLevels: 1,
            Format: windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_R8G8B8A8_UNORM,
            SampleDesc: windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            ..Default::default()
        };
        // SAFETY: a valid description.
        let Some(t) = (unsafe { texture(&host.device, &desc, D3D12_RESOURCE_STATE_COMMON) }) else { return };
        assert_eq!(crate::host::references(&t), 1, "what the texture holds is no reference to it");
        let resting = || lock(&TEXTURES).resting.len();
        let before = resting();
        let other = t.clone();
        drop(t);
        assert_eq!(resting(), before);
        drop(other);
        assert_eq!(resting(), before + 1);
        // SAFETY: the piece's mapping, 4096 bytes of it ours.
        unsafe {
            let (piece, _, at, data) = staging(host, 4096).unwrap();
            assert!(at.is_multiple_of(512));
            std::ptr::write_bytes(data, 0xAB, 4096);
            drop(piece);
            lock(&STAGING).rested(u64::MAX);
            let (_piece, _, _, data) = staging(host, 4096).unwrap();
            assert!((0..4096).all(|i| *data.add(i) == 0));
            // SAFETY: plain query.
            assert!(host.device.GetDeviceRemovedReason().is_ok());
        }
    }

    #[test]
    fn card_blocks_grow_only_with_room_and_under_the_line() {
        const MIB: u64 = 1 << 20;
        assert_eq!(card_headroom(false, Some((1000 * MIB, 9000 * MIB))), 0);
        assert_eq!(card_headroom(true, None), u64::MAX);
        assert_eq!(card_headroom(true, Some((8000 * MIB, 9000 * MIB))), 1000 * MIB);
        assert_eq!(card_headroom(true, Some((9500 * MIB, 9000 * MIB))), 0);
        // A block taken from what is left, until less than a block is.
        let left = AtomicU64::new(BLOCK + BLOCK / 2);
        assert!(take_headroom(&left));
        assert!(!take_headroom(&left));
        assert_eq!(left.load(Ordering::Relaxed), BLOCK / 2);
        let unknown = AtomicU64::new(u64::MAX);
        assert!(take_headroom(&unknown) && take_headroom(&unknown));
    }

    #[test]
    fn parked_blocks_stop_short_of_the_shared_budget_and_the_pcs_floors() {
        const GIB: u64 = 1 << 30;
        let floors = (GIB, 2 * GIB);
        let card = |shared_used: u64| Some([16 * GIB, 14 * GIB, 24 * GIB, shared_used]);
        // 24 GB shared: 3 GB of it kept free.
        assert_eq!(park_shared_headroom(card(GIB), Some(8 * GIB), floors.0, Some(8 * GIB), floors.1, false), 20 * GIB);
        assert_eq!(park_shared_headroom(card(22 * GIB), Some(8 * GIB), floors.0, Some(8 * GIB), floors.1, false), 0);
        // The PC's own memory or commit low, or the commit critical: none.
        assert_eq!(park_shared_headroom(card(GIB), Some(GIB / 2), floors.0, Some(8 * GIB), floors.1, false), 0);
        assert_eq!(park_shared_headroom(card(GIB), Some(8 * GIB), floors.0, Some(GIB), floors.1, false), 0);
        assert_eq!(park_shared_headroom(card(GIB), Some(8 * GIB), floors.0, Some(8 * GIB), floors.1, true), 0);
        // Nothing known of the shared budget: only the floors bound it.
        assert_eq!(park_shared_headroom(None, Some(8 * GIB), floors.0, Some(8 * GIB), floors.1, false), u64::MAX);
        // A small budget keeps half of it at most.
        assert_eq!(park_shared_keep_free(2 * GIB), GIB);
        assert_eq!(park_shared_keep_free(8 * GIB), 2 * GIB);
    }
}
