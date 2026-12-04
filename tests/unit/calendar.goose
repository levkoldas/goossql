import goossql from "../../src";
import goossql.calendar;

fn main() {
    assert(gs_calendar::parse_date("0001-01-01").value == 0);
    assert(gs_calendar::parse_date("1970-01-01").value == 719162);
    assert(gs_calendar::parse_date("9999-12-31").value == 3652058);
    assert(gs_calendar::parse_date("1900-02-29").status == 1005);
    assert(gs_calendar::parse_date("2000-02-29").status == 0);
    assert(gs_calendar::parse_date("0000-01-01").status == 1005);
    assert(gs_calendar::parse_date("2024-13-01").status == 1005);
    assert(gs_calendar::parse_date("2024-04-31").status == 1005);
    assert(gs_calendar::parse_timestamp("1970-01-01T00:00:00Z").value == 0);
    assert(gs_calendar::parse_timestamp("1970-01-01T01:00:00+01:00").value == 0);
    assert(gs_calendar::parse_timestamp("1969-12-31T23:00:00-01:00").value == 0);
    assert(gs_calendar::parse_timestamp("1970-01-01T00:00:00.1Z").value == 100000);
    assert(gs_calendar::parse_timestamp("0001-01-01T00:00:00Z").value == gs_calendar::FIRST_TIMESTAMP);
    assert(gs_calendar::parse_timestamp("9999-12-31T23:59:59.999999Z").value == gs_calendar::LAST_TIMESTAMP);
    assert(gs_calendar::parse_timestamp("0001-01-01T00:00:00+00:01").status == 1005);
    assert(gs_calendar::parse_timestamp("9999-12-31T23:59:59-00:01").status == 1005);
    assert(gs_calendar::parse_timestamp("2000-01-01T00:00:60Z").status == 1005);
    assert(gs_calendar::parse_timestamp("2000-01-01T00:00:00.1234567Z").status == 1005);
    assert(gs_calendar::parse_timestamp("2000-01-01T00:00:00").status == 1005);
    assert(gs_calendar::date_add_days(0,-9223372036854775808).status == 1005);
    assert(gs_calendar::date_add_days(3652058,9223372036854775807).status == 1005);
    assert(gs_calendar::timestamp_add_micros(0,-9223372036854775808).status == 1005);
    assert(gs_calendar::timestamp_add_micros(0,9223372036854775807).status == 1005);
    for year in 1..10000 {
        for month in 1..13 {
            for day in 1..gs_calendar::month_days(year,month) + 1 {
                let encoded = gs_calendar::date(year,month,day);
                assert(encoded.status == 0);
                let decoded = gs_calendar::civil(encoded.value);
                assert(decoded.status == 0);
                assert(decoded.value.year == year && decoded.value.month == month && decoded.value.day == day);
            }
        }
    }
    print("Gregorian date and timestamp scenarios passed");
}
