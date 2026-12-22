//! Shared timing and admission limits for a user's continuous connection intent.
use std::time::Duration;

pub const RETRY_INTERVAL: Duration = Duration::from_secs(1);
pub const NETWORK_SETTLE: Duration = Duration::from_millis(100);
pub const AUTOMATIC_CANDIDATE_LIMIT: usize = 14;
pub const H3_CANDIDATE_LIMIT: usize = 8;
pub const H2_CANDIDATE_LIMIT: usize = 10;
pub const TRANSPORT_RACE_DELAY: Duration = Duration::from_millis(250);

/// 重连退避：前 3 次失败固定 1 秒（快速恢复），之后指数退避 2/4/8/16 秒，
/// 上限 30 秒。attempt 为连续失败次数（从 1 起，0 按第 1 次处理）。
/// 抖动由 attempt 确定性伪随机生成（0-500ms），不引入 rand 依赖；
/// 抖动幅度小于相邻档位间隔，保证整体单调不减，封顶后固定 30 秒。
pub fn retry_backoff(attempt: u32) -> Duration {
    if attempt <= 3 {
        return RETRY_INTERVAL;
    }
    // attempt=4 -> 2s, 5 -> 4s, 6 -> 8s, 7 -> 16s, >=8 -> 30s 封顶。
    let shift = (attempt - 3).min(5);
    let base_secs = (1u64 << shift).min(30);
    if base_secs >= 30 {
        return Duration::from_secs(30);
    }
    let jitter_ms = u64::from(attempt.wrapping_mul(2_654_435_761) >> 24) % 501;
    Duration::from_secs(base_secs) + Duration::from_millis(jitter_ms)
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
        // 前 3 次固定 1 秒。
        for attempt in 0..=3 {
            assert_eq!(retry_backoff(attempt), Duration::from_secs(1));
        }
        // 之后指数退避（带 <=500ms 确定性抖动），单调不减。
        let mut previous = retry_backoff(3);
        for attempt in 4..=20 {
            let backoff = retry_backoff(attempt);
            assert!(backoff >= previous, "attempt {attempt} 应单调不减");
            assert!(backoff <= Duration::from_secs(30), "attempt {attempt} 超过上限");
            previous = backoff;
        }
        assert!(retry_backoff(4) >= Duration::from_secs(2));
        assert!(retry_backoff(4) <= Duration::from_millis(2_500));
        assert!(retry_backoff(7) >= Duration::from_secs(16));
        // 封顶固定 30 秒，极大 attempt 不溢出。
        assert_eq!(retry_backoff(8), Duration::from_secs(30));
        assert_eq!(retry_backoff(u32::MAX), Duration::from_secs(30));
        // 确定性：同一 attempt 多次调用结果一致。
        assert_eq!(retry_backoff(5), retry_backoff(5));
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
