//! Measurements cover one approved desktop stream only. No third-party
//! probes, wall-clock timestamps, guessed route or machine identifiers.
use base::message_proto::TestDelay;
use hbb_common::tokio::time::{Duration, Instant};
use serde::Serialize;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct LinkSample {
    pub video_kbps: u64,
    pub video_bytes: u64,
    pub idle_ms: u32,
    pub reply: u64,
    pub transport: Option<&'static str>,
    pub rtt_ms: Option<u32>,
    pub route_cause: Option<&'static str>,
    pub direct_ms: Option<u64>,
}

pub(crate) struct LinkMeter {
    since: Instant,
    bytes: u64,
    total: u64,
    replies: u64,
    sequence: i64,
    pending: Option<(i64, Instant)>,
    last: Option<(u32, Instant)>,
}

impl LinkMeter {
    pub fn new(now: Instant) -> Self {
        Self {
            since: now,
            bytes: 0,
            total: 0,
            replies: 0,
            sequence: 0,
            pending: None,
            last: None,
        }
    }
    pub fn video(&mut self, size: usize) {
        self.bytes = self.bytes.saturating_add(size as u64);
        self.total = self.total.saturating_add(size as u64);
    }
    pub fn echo(&mut self, response: &TestDelay, now: Instant) {
        let Some((id, sent)) = self.pending else {
            return;
        };
        if !response.from_client || id != response.time {
            return;
        }
        self.pending = None;
        let elapsed = now.saturating_duration_since(sent);
        if elapsed <= Duration::from_secs(5) {
            self.replies = self.replies.saturating_add(1);
            self.last = Some((elapsed.as_millis() as u32, now));
        }
    }
    pub fn sample(&mut self, now: Instant) -> (LinkSample, Option<TestDelay>) {
        let ms = now.saturating_duration_since(self.since).as_millis().max(1);
        let video_kbps = ((self.bytes as u128 * 8 + ms / 2) / ms).min(u64::MAX as u128) as u64;
        self.bytes = 0;
        self.since = now;
        let rtt_ms = self
            .last
            .filter(|(_, t)| now.saturating_duration_since(*t) < Duration::from_secs(6))
            .map(|(v, _)| v);
        let probe = if matches!(self.pending,Some((_,t)) if now.saturating_duration_since(t) < Duration::from_secs(5))
        {
            None
        } else {
            self.sequence = self.sequence.wrapping_add(1);
            self.pending = Some((self.sequence, now));
            Some(TestDelay {
                time: self.sequence,
                from_client: true,
                ..Default::default()
            })
        };
        (
            LinkSample {
                video_kbps,
                video_bytes: self.total,
                idle_ms: 0,
                rtt_ms,
                reply: self.replies,
                transport: None,
                route_cause: crate::ROUTE_NOTE.get().map(|n| n.0),
                direct_ms: crate::ROUTE_NOTE.get().map(|n| n.1),
            },
            probe,
        )
    }
}
