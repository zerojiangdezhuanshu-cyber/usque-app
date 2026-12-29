//! Shared timing and admission limits for a user's continuous connection intent.
use std::time::Duration;

pub const RETRY_INTERVAL: Duration = Duration::from_secs(1);
pub const NETWORK_SETTLE: Duration = Duration::from_millis(100);
pub const AUTOMATIC_CANDIDATE_LIMIT: usize = 14;
pub const H3_CANDIDATE_LIMIT: usize = 8;
pub const H2_CANDIDATE_LIMIT: usize = 10;
pub const TRANSPORT_RACE_DELAY: Duration = Duration::from_millis(250);

/// 重连退避：前 3 次失败约 1 秒（快速恢复），之后指数退避 2/4/8/16 秒，
/// 上限 30 秒。attempt 为连续失败次数（从 1 起，0 按第 1 次处理）。
/// 抖动由 attempt 与进程级种子共同生成，不引入 rand 依赖：同一进程内
/// 确定性，不同客户端/进程则错开，避免网络恢复瞬间所有客户端在同一
/// 毫秒同步重试。快速档只加 0-100ms 小抖动，不拖慢恢复；封顶档为
/// 29.5-30 秒且逐 attempt 变化——若封顶抖动是进程级常量，同时失败的
/// 客户端会以完全相同的周期无限期同步重试。封顶档因此不保证单调，
/// 但始终落在 29.5-30 秒内；封顶之前单调不减。
pub fn retry_backoff(attempt: u32) -> Duration {
    if attempt <= 3 {
        return RETRY_INTERVAL + Duration::from_millis(jitter_ms(attempt.max(1)) / 5);
    }
    // attempt=4 -> 2s, 5 -> 4s, 6 -> 8s, 7 -> 16s, >=8 -> 30s 封顶。
    let shift = (attempt - 3).min(5);
    let base_secs = (1u64 << shift).min(30);
    if base_secs >= 30 {
        return Duration::from_millis(29_500 + jitter_ms(attempt));
    }
    let jitter_ms = jitter_ms(attempt);
    Duration::from_secs(base_secs) + Duration::from_millis(jitter_ms)
}

/// Transport-supervisor retry ceiling. The in-process supervisors own a
/// live TUN/proxy intent and can be woken instantly by a physical-network
/// event or an explicit recovery request, so their timer only bounds how
/// long recovery waits when no event arrives. A fixed 1 s cadence re-ran
/// the full endpoint race (dozens of H3 Initials plus H2 SYNs) every
/// second for hours on a blocked path: radio/battery drain and a
/// metronome fingerprint that invites carrier/edge rate limiting, which
/// then also slows the eventual recovery. Backing off to this ceiling
/// cuts long-outage dial volume roughly fivefold while the worst added
/// recovery delay stays at a few seconds; event wakeups are unaffected.
pub const TRANSPORT_RETRY_MAX_DELAY: Duration = Duration::from_secs(5);

/// Delay before a transport supervisor's next dial, given how many
/// consecutive dials (or short-lived sessions) have already failed.
/// Zero failures dial immediately; the first three failures keep the
/// ~1 s fast-recovery cadence, then `retry_backoff` grows to
/// `TRANSPORT_RETRY_MAX_DELAY` instead of the 30 s ceiling used by the
/// outer continuous-connection worker.
pub fn supervisor_retry_delay(consecutive_failures: u32) -> Duration {
    if consecutive_failures == 0 {
        Duration::ZERO
    } else {
        retry_backoff(consecutive_failures).min(TRANSPORT_RETRY_MAX_DELAY)
    }
}

fn jitter_ms(attempt: u32) -> u64 {
    static SEED: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    let seed = *SEED.get_or_init(|| {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.subsec_nanos())
            .unwrap_or(0);
        nanos ^ std::process::id().wrapping_mul(2_654_435_761)
    });
    u64::from((attempt.wrapping_mul(2_654_435_761) ^ seed) >> 8) % 501
}

pub fn liveness_timeout(rtt: Option<Duration>) -> Duration {
    rtt.map_or(Duration::from_secs(3), |rtt| rtt.saturating_mul(4))
        .clamp(Duration::from_secs(3), Duration::from_secs(10))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn android_service_uses_the_same_recovery_timing() {
        let android = include_str!(
            "../../../apps/usque_gui/android/app/src/main/kotlin/io/github/georgexie2333/usque/SessionNetworkRecovery.kt"
        );
        assert!(android.contains("RETRY_INTERVAL_MILLIS = 1_000L"));
        assert!(android.contains("NETWORK_SETTLE_MILLIS = 100L"));
        assert_eq!(RETRY_INTERVAL.as_millis(), 1_000);
        assert_eq!(NETWORK_SETTLE.as_millis(), 100);
    }

    #[test]
    fn retry_backoff_fast_then_exponential_capped() {
        // 前 3 次约 1 秒（0-100ms 小抖动）。
        for attempt in 0..=3 {
            let backoff = retry_backoff(attempt);
            assert!(backoff >= Duration::from_secs(1), "attempt {attempt}");
            assert!(backoff <= Duration::from_millis(1_100), "attempt {attempt}");
        }
        // 封顶之前指数退避（带 <=500ms 确定性抖动），单调不减。
        let mut previous = retry_backoff(3);
        for attempt in 4..=8 {
            let backoff = retry_backoff(attempt);
            assert!(backoff >= previous, "attempt {attempt} 应单调不减");
            assert!(
                backoff <= Duration::from_secs(30),
                "attempt {attempt} 超过上限"
            );
            previous = backoff;
        }
        // 封顶档逐 attempt 变化（不同步重试），但始终在 29.5-30 秒内。
        let capped: std::collections::HashSet<_> = (8..=40).map(retry_backoff).collect();
        assert!(capped.len() > 1, "封顶抖动不应是进程级常量");
        assert!(retry_backoff(4) >= Duration::from_secs(2));
        assert!(retry_backoff(4) <= Duration::from_millis(2_500));
        assert!(retry_backoff(7) >= Duration::from_secs(16));
        // 封顶 29.5-30 秒（带进程级抖动），极大 attempt 不溢出。
        for attempt in [8, 9, 100, u32::MAX] {
            let backoff = retry_backoff(attempt);
            assert!(
                backoff >= Duration::from_millis(29_500),
                "attempt {attempt}"
            );
            assert!(backoff <= Duration::from_secs(30), "attempt {attempt}");
        }
        // 确定性：同一 attempt 多次调用结果一致。
        assert_eq!(retry_backoff(5), retry_backoff(5));
    }

    #[test]
    fn supervisor_retry_is_immediate_then_fast_then_capped_at_five_seconds() {
        assert_eq!(supervisor_retry_delay(0), Duration::ZERO);
        for failures in 1..=3 {
            let delay = supervisor_retry_delay(failures);
            assert!(delay >= Duration::from_secs(1), "failures {failures}");
            assert!(delay <= Duration::from_millis(1_100), "failures {failures}");
        }
        // Growth past the fast tier, never past the transport ceiling,
        // even for an unbounded failure count.
        assert!(supervisor_retry_delay(4) >= Duration::from_secs(2));
        assert!(supervisor_retry_delay(5) >= Duration::from_secs(4));
        for failures in [6, 7, 8, 100, u32::MAX] {
            assert_eq!(
                supervisor_retry_delay(failures),
                TRANSPORT_RETRY_MAX_DELAY,
                "failures {failures}"
            );
        }
    }

    #[test]
    fn liveness_tracks_rtt_with_a_bounded_deadline() {
        assert_eq!(liveness_timeout(None), Duration::from_secs(3));
        assert_eq!(
            liveness_timeout(Some(Duration::from_millis(100))),
            Duration::from_secs(3)
        );
        assert_eq!(
            liveness_timeout(Some(Duration::from_secs(1))),
            Duration::from_secs(4)
        );
        assert_eq!(
            liveness_timeout(Some(Duration::from_secs(4))),
            Duration::from_secs(10)
        );
    }
}
