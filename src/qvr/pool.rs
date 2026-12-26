// One pool per recorder connection. No I/O while the mutex is held.
use anyhow::{Result, bail};
use std::sync::{
    Condvar, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Priority {
    Close,
    Playback,
    Background,
}

#[derive(Default)]
struct State {
    limit: usize,
    active: usize,
    waiting: [usize; 3],
    resume: Option<Instant>,
    last_busy: Option<Instant>,
    penalty: u32,
}

pub(super) struct Pool {
    pub(super) disconnected: AtomicBool,
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Clone, Copy)]
pub(super) struct Requests<'a> {
    pub pool: &'a Pool,
    pub priority: Priority,
    cancel: Option<&'a AtomicBool>,
}

pub(super) struct Permit<'a>(&'a Pool);
impl Drop for Permit<'_> {
    fn drop(&mut self) {
        self.0.state.lock().unwrap().active -= 1;
        self.0.changed.notify_all();
    }
}

impl Pool {
    pub fn new(limit: usize) -> Self {
        Self {
            disconnected: AtomicBool::new(false),
            state: Mutex::new(State {
                limit: limit.clamp(1, 16),
                ..State::default()
            }),
            changed: Condvar::new(),
        }
    }
    // Existing transfers keep their permits. A lower limit drains naturally.
    pub fn set_limit(&self, limit: usize) {
        self.state.lock().unwrap().limit = limit.clamp(1, 16);
        self.changed.notify_all();
    }

    pub fn requests<'a>(
        &'a self,
        priority: Priority,
        cancel: Option<&'a AtomicBool>,
    ) -> Requests<'a> {
        Requests {
            pool: self,
            priority,
            cancel,
        }
    }

    // Give background preview requests extra time to recover, so a failed
    // image doesn't turn into an immediate QPlay fallback or a permanent miss.
    pub fn preview_delay(&self) -> Duration {
        let s = self.state.lock().unwrap();
        let Some(last) = s.last_busy else {
            return Duration::ZERO;
        };
        let resume = s.resume.unwrap_or(last).max(last + Duration::from_secs(10));
        resume.saturating_duration_since(Instant::now())
    }

    // Coalesce concurrent overload responses. Release waiters gradually
    // after the cooldown rather than sending the whole backlog at once.
    pub fn busy(&self, retry_after: Option<u64>) {
        let now = Instant::now();
        let mut s = self.state.lock().unwrap();
        if s.last_busy
            .is_none_or(|t| now.duration_since(t) >= Duration::from_secs(1))
        {
            s.penalty = if s
                .last_busy
                .is_some_and(|t| now.duration_since(t) < Duration::from_secs(30))
            {
                (s.penalty + 1).min(4)
            } else {
                0
            };
        }
        let delay = Duration::from_secs((1 << s.penalty).max(retry_after.unwrap_or(0).min(300)));
        s.last_busy = Some(now);
        s.resume = Some(s.resume.unwrap_or(now).max(now + delay));
        drop(s);
        trace!("Recorder busy cooldown_ms={}", delay.as_millis());
        self.changed.notify_all();
    }
}

impl<'a> Requests<'a> {
    pub fn acquire(self) -> Result<Permit<'a>> {
        let pool = self.pool;
        let mut s = pool.state.lock().unwrap();
        let rank = self.priority as usize;
        s.waiting[rank] += 1;
        let start = Instant::now();
        loop {
            let now = Instant::now();
            let cooldown = s.resume.unwrap_or(now).saturating_duration_since(now);
            if self.cancel.is_some_and(|flag| flag.load(Ordering::Relaxed)) {
                s.waiting[rank] -= 1;
                pool.changed.notify_all();
                bail!("Cancelled")
            }
            if self.priority != Priority::Close
                && (cooldown > Duration::from_secs(10)
                    || now.duration_since(start) > Duration::from_secs(20))
            {
                s.waiting[rank] -= 1;
                pool.changed.notify_all();
                bail!("Recorder busy. Try again shortly.")
            }
            if cooldown.is_zero() && s.active < s.limit && s.waiting[..rank].iter().all(|&n| n == 0)
            {
                s.waiting[rank] -= 1;
                s.active += 1;
                if s.last_busy
                    .is_some_and(|t| now.duration_since(t) < Duration::from_secs(15))
                {
                    s.resume = Some(now + Duration::from_millis(120));
                }
                let (active, limit) = (s.active, s.limit);
                drop(s);
                trace!(
                    "HTTP pool {:?} active={}/{} waited_ms={}",
                    self.priority,
                    active,
                    limit,
                    start.elapsed().as_millis()
                );
                return Ok(Permit(pool));
            }
            let poll = Duration::from_millis(75);
            let delay = if cooldown.is_zero() {
                poll
            } else {
                poll.min(cooldown)
            };
            s = pool.changed.wait_timeout(s, delay).unwrap().0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::Barrier, thread};

    #[test]
    fn resize_pool_with_transfers_in_flight() {
        let pool = Pool::new(1);
        let requests = pool.requests(Priority::Playback, None);
        let held = requests.acquire().unwrap();
        thread::scope(|scope| {
            let waiter = scope.spawn(|| requests.acquire().unwrap());
            while pool.state.lock().unwrap().waiting[1] == 0 {
                thread::yield_now();
            }
            pool.set_limit(2);
            let second = waiter.join().unwrap();
            pool.set_limit(0);
            assert_eq!(pool.state.lock().unwrap().active, 2);
            assert_eq!(pool.state.lock().unwrap().limit, 1);
            drop((held, second));
            let _permit = requests.acquire().unwrap();
            pool.set_limit(17);
            assert_eq!(pool.state.lock().unwrap().limit, 16);
        });
    }

    #[test]
    fn bounded_and_reusable() {
        let pool = Pool::new(4);
        let barrier = Barrier::new(4);
        thread::scope(|scope| {
            for _ in 0..4 {
                scope.spawn(|| {
                    let _permit = pool.requests(Priority::Playback, None).acquire().unwrap();
                    barrier.wait();
                    assert!(pool.state.lock().unwrap().active <= 4);
                    barrier.wait();
                });
            }
        });
        assert_eq!(pool.state.lock().unwrap().active, 0);
    }

    #[test]
    fn close_precedes_playback_and_previews() {
        let pool = Pool::new(1);
        let hold = pool.requests(Priority::Playback, None).acquire().unwrap();
        let order = Mutex::new(Vec::new());
        thread::scope(|scope| {
            for priority in [Priority::Background, Priority::Playback, Priority::Close] {
                let (p, o) = (&pool, &order);
                scope.spawn(move || {
                    let _permit = p.requests(priority, None).acquire().unwrap();
                    o.lock().unwrap().push(priority);
                });
            }
            while pool.state.lock().unwrap().waiting != [1, 1, 1] {
                thread::yield_now()
            }
            drop(hold);
        });
        assert_eq!(
            *order.lock().unwrap(),
            [Priority::Close, Priority::Playback, Priority::Background]
        );
    }

    #[test]
    fn shared_backoff_and_cancel() {
        let pool = Pool::new(4);
        assert!(pool.preview_delay().is_zero());
        pool.busy(Some(3));
        assert!(pool.preview_delay() > Duration::from_secs(8));
        pool.busy(None);
        let s = pool.state.lock().unwrap();
        assert!(
            s.resume.unwrap().saturating_duration_since(Instant::now()) > Duration::from_secs(2)
        );
        assert_eq!(s.penalty, 0);
        drop(s);
        let cancelled = AtomicBool::new(true);
        assert!(
            pool.requests(Priority::Background, Some(&cancelled))
                .acquire()
                .is_err()
        );
        assert_eq!(pool.state.lock().unwrap().waiting, [0; 3]);
    }
}
