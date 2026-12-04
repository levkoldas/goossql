namespace gs_calendar;

const RANGE: i32 = 1005;
const LAST_DAY: i64 = 3652058;
const UNIX_DAY: i64 = 719162;
const DAY_MICROS: i64 = 86400000000;
const FIRST_TIMESTAMP: i64 = -62135596800000000;
const LAST_TIMESTAMP: i64 = 253402300799999999;

struct Result { status: i32 = 0, value: i64 = 0 }
struct Civil { year: i64 = 1, month: i64 = 1, day: i64 = 1 }
struct CivilResult { status: i32 = 0, value: Civil = Civil {} }

fn leap_year(year: i64) -> bool {
    return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
}
fn month_days(year: i64, month: i64) -> i64 {
    if month == 2 { return if leap_year(year) { 29 } else { 28 }; }
    if month == 4 || month == 6 || month == 9 || month == 11 { return 30; }
    return 31;
}
fn year_start(year: i64) -> i64 {
    let previous = year - 1;
    return previous * 365 + previous / 4 - previous / 100 + previous / 400;
}
fn date(year: i64, month: i64, day: i64) -> Result {
    if year < 1 || year > 9999 || month < 1 || month > 12 {
        return Result { status: RANGE };
    }
    if day < 1 || day > month_days(year,month) { return Result { status: RANGE }; }
    var ordinal = year_start(year) + day - 1;
    for m in 1..month { ordinal += month_days(year,m); }
    return Result { value: ordinal };
}
fn civil(ordinal: i64) -> CivilResult {
    if ordinal < 0 || ordinal > LAST_DAY { return CivilResult { status: RANGE }; }
    var lower: i64 = 1;
    var upper: i64 = 10000;
    while lower + 1 < upper {
        let middle = lower + (upper - lower) / 2;
        if year_start(middle) <= ordinal { lower = middle; } else { upper = middle; }
    }
    var remaining = ordinal - year_start(lower);
    var month: i64 = 1;
    while remaining >= month_days(lower,month) {
        remaining -= month_days(lower,month);
        month += 1;
    }
    return CivilResult { value: Civil { lower,month,remaining + 1 } };
}
fn digits(text: const u8[:], start: i64, count: i64) -> Result {
    if start < 0 || count < 1 || start > text.len || count > text.len - start || count > 6 {
        return Result { status: RANGE };
    }
    var value: i64 = 0;
    for i in start..start + count {
        if text[i] < '0' || text[i] > '9' { return Result { status: RANGE }; }
        value = value * 10 + (text[i] - '0') as i64;
    }
    return Result { value: value };
}
fn parse_date(text: const u8[:]) -> Result {
    if text.len != 10 { return Result { status: RANGE }; }
    if text[4] != '-' || text[7] != '-' { return Result { status: RANGE }; }
    let year = digits(text,0,4);
    let month = digits(text,5,2);
    let day = digits(text,8,2);
    if year.status != 0 || month.status != 0 || day.status != 0 { return Result { status: RANGE }; }
    return date(year.value,month.value,day.value);
}
fn parse_timestamp(text: const u8[:]) -> Result {
    if text.len < 20 { return Result { status: RANGE }; }
    let day = parse_date(text[..10]);
    if day.status != 0 { return day; }
    if (text[10] != 'T' && text[10] != 't') || text[13] != ':' || text[16] != ':' {
        return Result { status: RANGE };
    }
    let hour = digits(text,11,2);
    let minute = digits(text,14,2);
    let second = digits(text,17,2);
    if hour.status != 0 || minute.status != 0 || second.status != 0 ||
       hour.value > 23 || minute.value > 59 || second.value > 59 { return Result { status: RANGE }; }
    var position: i64 = 19;
    var fraction: i64 = 0;
    if text[position] == '.' {
        position += 1;
        let start = position;
        while position < text.len && text[position] >= '0' && text[position] <= '9' { position += 1; }
        let count = position - start;
        if count < 1 || count > 6 { return Result { status: RANGE }; }
        fraction = digits(text,start,count).value;
        for i in count..6 { fraction *= 10; }
    }
    if position >= text.len { return Result { status: RANGE }; }
    var offset: i64 = 0;
    if text[position] == 'Z' || text[position] == 'z' {
        if position + 1 != text.len { return Result { status: RANGE }; }
    } else {
        if text.len - position != 6 || (text[position] != '+' && text[position] != '-') || text[position + 3] != ':' {
            return Result { status: RANGE };
        }
        let offset_hour = digits(text,position + 1,2);
        let offset_minute = digits(text,position + 4,2);
        if offset_hour.status != 0 || offset_minute.status != 0 || offset_hour.value > 23 || offset_minute.value > 59 {
            return Result { status: RANGE };
        }
        offset = (offset_hour.value * 60 + offset_minute.value) * 60000000;
        if text[position] == '-' { offset = -offset; }
    }
    let value = (day.value - UNIX_DAY) * DAY_MICROS +
        (hour.value * 3600 + minute.value * 60 + second.value) * 1000000 + fraction - offset;
    if value < FIRST_TIMESTAMP || value > LAST_TIMESTAMP { return Result { status: RANGE }; }
    return Result { value: value };
}
fn date_add_days(ordinal: i64, delta: i64) -> Result {
    if ordinal < 0 || ordinal > LAST_DAY || delta < -ordinal || delta > LAST_DAY - ordinal {
        return Result { status: RANGE };
    }
    return Result { value: ordinal + delta };
}
fn timestamp_add_micros(value: i64, delta: i64) -> Result {
    if value < FIRST_TIMESTAMP || value > LAST_TIMESTAMP { return Result { status: RANGE }; }
    if delta < FIRST_TIMESTAMP - value || delta > LAST_TIMESTAMP - value { return Result { status: RANGE }; }
    return Result { value: value + delta };
}
fn date_diff_days(first: i64, second: i64) -> Result {
    if first < 0 || first > LAST_DAY || second < 0 || second > LAST_DAY { return Result { status: RANGE }; }
    return Result { value: first - second };
}
fn timestamp_diff_micros(first: i64, second: i64) -> Result {
    if first < FIRST_TIMESTAMP || first > LAST_TIMESTAMP || second < FIRST_TIMESTAMP || second > LAST_TIMESTAMP {
        return Result { status: RANGE };
    }
    return Result { value: first - second };
}
