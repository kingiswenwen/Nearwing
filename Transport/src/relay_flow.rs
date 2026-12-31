//! Relay-only backpressure. A local TCP write may only have reached a TUN
//! buffer. A standard TestDelay echo after the picture means the remote
//! transport read through it. It does not imply display or grant permission.
use super::*;
use std::collections::VecDeque;

const ECHO_TIMEOUT: Duration = Duration::from_secs(2);

pub(super) struct RelayWindow {
    next: i64,
    limit: usize,
    budget: usize,
    outstanding: VecDeque<(i64, usize)>,
    bytes: usize,
    deadline: Option<Instant>,
    confirmed: bool,
}

impl RelayWindow {
    pub(super) fn new(direct: bool, kbps: u32, fps: u32) -> Option<Self> {
        if direct || kbps == 0 || fps == 0 {
            return None;
        }
        // Around 120 ms of media, capped in both bytes and frame count.
        // The queue holds only receipts, never a captured image or packet.
        let limit = (fps as usize * 120).div_ceil(1000).clamp(2, 8);
        Some(Self {
            next: 0,
            limit,
            budget: (kbps as usize * 15).clamp(4096, MAX_VIDEO),
            outstanding: VecDeque::with_capacity(limit),
            bytes: 0,
            deadline: None,
            confirmed: false,
        })
    }

    fn full(&self) -> bool {
        self.outstanding.len() >= self.limit || self.bytes >= self.budget
    }

    pub(super) fn sent(&mut self, size: usize, first: bool, now: Instant) -> ResultType<TestDelay> {
        if self.deadline.is_some() || self.outstanding.len() >= self.limit || size > MAX_VIDEO {
            bail!("Unexpected additional relay frame")
        }
        self.next = self
            .next
            .checked_add(1)
            .context("Frame counter exhausted")?;
        self.outstanding.push_back((self.next, size));
        self.bytes += size;
        // The first receipt also opens the host input gate. Never hold that
        // notification behind remote input or the display-change barrier.
        if !first && self.full() {
            self.deadline = Some(now + ECHO_TIMEOUT);
        }
        Ok(TestDelay {
            time: self.next,
            ..Default::default()
        })
    }

    pub(super) fn deadline(&self) -> Option<Instant> {
        self.deadline
    }

    // Only an actual in-flight marker can return credit. Late, duplicated
    // or arbitrary replies cannot clear a newer stream's window.
    pub(super) fn echo(&mut self, time: i64) -> bool {
        let Some(pos) = self.outstanding.iter().position(|item| item.0 == time) else {
            return false;
        };
        self.confirmed = true;
        for (_, size) in self.outstanding.drain(..=pos) {
            self.bytes -= size;
        }
        if !self.full() && self.deadline.take().is_some() {
            return true;
        }
        false
    }

    pub(super) fn reset_stream(&mut self) {
        self.outstanding.clear();
        self.bytes = 0;
        self.deadline = None;
    }

    pub(super) fn ever_confirmed(&self) -> bool {
        self.confirmed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_window_waits_for_an_actual_echo_on_the_current_stream() {
        assert!(RelayWindow::new(true, 900, 60).is_none());
        assert!(RelayWindow::new(false, 0, 60).is_none());
        let mut flow = RelayWindow::new(false, 900, 30).unwrap();
        let now = Instant::now();
        let first = flow.sent(72000, true, now).unwrap();
        assert!(!first.from_client && flow.deadline().is_none());
        let second = flow.sent(4000, false, now).unwrap();
        assert_eq!(flow.deadline(), Some(now + ECHO_TIMEOUT));
        assert!(flow.sent(1, false, now).is_err());
        assert!(!flow.echo(0) && !flow.echo(second.time + 1));
        assert!(flow.echo(first.time));
        assert!(flow.ever_confirmed());
        assert!(!flow.echo(first.time));
        assert!(flow.deadline().is_none());
        flow.reset_stream();
        let current = flow.sent(25000, true, now).unwrap();
        let next = flow.sent(27000, false, now).unwrap();
        assert!(!flow.echo(second.time));
        assert!(!flow.echo(current.time));
        assert!(flow.echo(next.time));
        assert_eq!(flow.bytes, 0);
        assert!(!flow.echo(next.time));
    }

    #[test]
    fn tiny_frames_also_have_a_bounded_pipeline_and_no_idle_timer() {
        let mut w = RelayWindow::new(false, 12000, 60).unwrap();
        let now = Instant::now();
        assert_eq!(w.limit, 8);
        for n in 0..8 {
            assert!(w.deadline().is_none());
            w.sent(320, n == 0, now).unwrap();
        }
        assert!(w.deadline().is_some());
        assert!(w.echo(8));
        assert!(w.outstanding.is_empty());
        assert!(w.deadline().is_none());
    }
}
