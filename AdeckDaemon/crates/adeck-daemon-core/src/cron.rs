use anyhow::{Result, bail};
use chrono::{DateTime, Datelike, Duration, FixedOffset, Timelike, Utc};

/// Lightweight zero-dependency 5-field standard cron expression evaluator:
/// `minute(0-59) hour(0-23) day-of-month(1-31) month(1-12) day-of-week(0-6, 0=Sun, 7=Sun)`
#[derive(Debug, Clone)]
pub struct CronSchedule {
    minutes: [bool; 60],
    hours: [bool; 24],
    dom: [bool; 32],
    months: [bool; 13],
    dow: [bool; 7],
    dom_any: bool,
    dow_any: bool,
}

impl CronSchedule {
    pub fn parse(expr: &str) -> Result<Self> {
        let fields: Vec<&str> = expr.split_whitespace().collect();
        if fields.len() != 5 {
            bail!(
                "cron expression must have 5 fields (minute hour dom month dow), got {}",
                fields.len()
            );
        }

        let mut minutes = [false; 60];
        parse_field(fields[0], 0, 59, &mut minutes, false)?;

        let mut hours = [false; 24];
        parse_field(fields[1], 0, 23, &mut hours, false)?;

        let mut dom = [false; 32];
        let dom_any = fields[2] == "*";
        parse_field(fields[2], 1, 31, &mut dom, false)?;

        let mut months = [false; 13];
        parse_field(fields[3], 1, 12, &mut months, false)?;

        let mut dow = [false; 7];
        let dow_any = fields[4] == "*";
        parse_field(fields[4], 0, 7, &mut dow, true)?;

        Ok(Self {
            minutes,
            hours,
            dom,
            months,
            dow,
            dom_any,
            dow_any,
        })
    }

    /// Compute the next fire timestamp strictly after `after_utc`, evaluated in the
    /// specified timezone offset (minutes east of UTC, e.g. `+480` for Asia/Shanghai).
    pub fn next_after(&self, after_utc: DateTime<Utc>, tz_offset_mins: i32) -> Result<DateTime<Utc>> {
        let offset = FixedOffset::east_opt(tz_offset_mins * 60)
            .unwrap_or_else(|| FixedOffset::east_opt(0).unwrap());
        let local = after_utc.with_timezone(&offset);
        // Start searching at the next whole minute strictly after `after_utc`.
        let truncated = local
            .with_second(0)
            .and_then(|d| d.with_nanosecond(0))
            .unwrap_or(local);
        let mut cur = truncated + Duration::minutes(1);

        // Bound search to 4 years (~2.1M minutes, skipping non-matching days/hours rapidly).
        let limit = cur + Duration::days(366 * 4);
        while cur <= limit {
            let month = cur.month() as usize;
            if !self.months[month] {
                cur = next_month_start(cur);
                continue;
            }
            let day = cur.day() as usize;
            let weekday = cur.weekday().num_days_from_sunday() as usize;
            let day_match = if self.dom_any && self.dow_any {
                true
            } else if self.dom_any {
                self.dow[weekday]
            } else if self.dow_any {
                self.dom[day]
            } else {
                self.dom[day] || self.dow[weekday]
            };
            if !day_match {
                cur = next_day_start(cur);
                continue;
            }
            let hour = cur.hour() as usize;
            if !self.hours[hour] {
                cur = (cur + Duration::hours(1))
                    .with_minute(0)
                    .unwrap_or(cur + Duration::hours(1));
                continue;
            }
            let min = cur.minute() as usize;
            if !self.minutes[min] {
                cur += Duration::minutes(1);
                continue;
            }
            return Ok(cur.with_timezone(&Utc));
        }
        bail!("cron expression has no matching run time within 4 years")
    }
}

/// Parse timezone name or offset string into minutes east of UTC.
/// Supports `UTC`, `Asia/Shanghai`, `Asia/Tokyo`, `America/Los_Angeles`, `America/New_York`,
/// `Europe/London`, or numeric offsets like `+08:00`, `-05:00`, `+0800`.
pub fn parse_tz_offset_minutes(tz: &str) -> i32 {
    let t = tz.trim();
    if t.is_empty() || t.eq_ignore_ascii_case("local") {
        return chrono::Local::now().offset().local_minus_utc() / 60;
    }
    match t {
        "UTC" | "GMT" | "Z" => return 0,
        "Asia/Shanghai" | "Asia/Singapore" | "Asia/Hong_Kong" | "CST" => return 8 * 60,
        "Asia/Tokyo" | "JST" => return 9 * 60,
        "America/Los_Angeles" | "PST" => return -8 * 60,
        "America/New_York" | "EST" => return -5 * 60,
        "Europe/London" => return 0,
        "Europe/Berlin" | "Europe/Paris" => return 60,
        _ => {}
    }
    let sign = if let Some(rest) = t.strip_prefix('+') {
        (1, rest)
    } else if let Some(rest) = t.strip_prefix('-') {
        (-1, rest)
    } else {
        return 0;
    };
    let clean: String = sign.1.chars().filter(|c| c.is_ascii_digit()).collect();
    if clean.len() == 4
        && let (Ok(h), Ok(m)) = (clean[0..2].parse::<i32>(), clean[2..4].parse::<i32>())
    {
        return sign.0 * (h * 60 + m);
    }
    if clean.len() == 2
        && let Ok(h) = clean.parse::<i32>()
    {
        return sign.0 * h * 60;
    }
    0
}

fn next_day_start(dt: DateTime<FixedOffset>) -> DateTime<FixedOffset> {
    (dt + Duration::days(1))
        .with_hour(0)
        .and_then(|d| d.with_minute(0))
        .unwrap_or(dt + Duration::days(1))
}

fn next_month_start(dt: DateTime<FixedOffset>) -> DateTime<FixedOffset> {
    let (y, m) = if dt.month() == 12 {
        (dt.year() + 1, 1)
    } else {
        (dt.year(), dt.month() + 1)
    };
    dt.with_day(1)
        .and_then(|d| d.with_month(m))
        .and_then(|d| d.with_year(y))
        .and_then(|d| d.with_hour(0))
        .and_then(|d| d.with_minute(0))
        .unwrap_or_else(|| next_day_start(dt))
}

fn parse_field(field: &str, min: usize, max: usize, out: &mut [bool], is_dow: bool) -> Result<()> {
    for part in field.split(',') {
        let part = part.trim();
        if part.is_empty() {
            bail!("empty cron field segment");
        }
        let (range_part, step) = if let Some((lhs, rhs)) = part.split_once('/') {
            let s: usize = rhs.parse().map_err(|_| anyhow::anyhow!("invalid cron step '{rhs}'"))?;
            if s == 0 {
                bail!("cron step cannot be 0");
            }
            (lhs, s)
        } else {
            (part, 1)
        };

        let (start, end) = if range_part == "*" {
            (min, max)
        } else if let Some((a, b)) = range_part.split_once('-') {
            let sa: usize = a.parse().map_err(|_| anyhow::anyhow!("invalid cron bound '{a}'"))?;
            let sb: usize = b.parse().map_err(|_| anyhow::anyhow!("invalid cron bound '{b}'"))?;
            if sa < min || sb > max || sa > sb {
                bail!("cron range '{range_part}' out of bounds [{min}, {max}]");
            }
            (sa, sb)
        } else {
            let v: usize = range_part
                .parse()
                .map_err(|_| anyhow::anyhow!("invalid cron value '{range_part}'"))?;
            if v < min || v > max {
                bail!("cron value '{v}' out of bounds [{min}, {max}]");
            }
            (v, if part.contains('/') { max } else { v })
        };

        let mut cur = start;
        while cur <= end {
            let idx = if is_dow && cur == 7 { 0 } else { cur };
            if idx < out.len() {
                out[idx] = true;
            }
            cur += step;
        }
    }
    if !out.iter().any(|&v| v) {
        bail!("cron field '{field}' matched no values");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    #[test]
    fn parses_weekday_morning_cron_in_shanghai_tz() {
        // Every weekday at 09:00 Asia/Shanghai (+08:00)
        let sched = CronSchedule::parse("0 9 * * 1-5").unwrap();
        // Friday 2026-12-18 02:00 UTC == Friday 10:00 +08:00 -> next is Monday 2026-12-21 09:00 +08:00 == 01:00 UTC
        let base = Utc.with_ymd_and_hms(2026, 12, 18, 2, 0, 0).unwrap();
        let next = sched.next_after(base, parse_tz_offset_minutes("Asia/Shanghai")).unwrap();
        assert_eq!(next, Utc.with_ymd_and_hms(2026, 12, 21, 1, 0, 0).unwrap());
    }

    #[test]
    fn parses_step_expression() {
        let sched = CronSchedule::parse("*/15 * * * *").unwrap();
        let base = Utc.with_ymd_and_hms(2026, 12, 17, 10, 14, 30).unwrap();
        let next = sched.next_after(base, 0).unwrap();
        assert_eq!(next, Utc.with_ymd_and_hms(2026, 12, 17, 10, 15, 0).unwrap());
    }

    #[test]
    fn rejects_invalid_cron_expressions() {
        assert!(CronSchedule::parse("* * *").is_err());
        assert!(CronSchedule::parse("61 * * * *").is_err());
        assert!(CronSchedule::parse("*/0 * * * *").is_err());
    }
}
