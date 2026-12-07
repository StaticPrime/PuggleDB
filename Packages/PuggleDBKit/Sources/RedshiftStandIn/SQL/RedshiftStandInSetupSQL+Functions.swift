extension RedshiftStandInSetupSQL {
    /// Redshift's functions that PostgreSQL lacks or has with other meanings, each following its page in the SQL
    /// functions reference (https://docs.aws.amazon.com/redshift/latest/dg/c_SQL_functions.html): the date and time
    /// functions (GETDATE, SYSDATE, DATEADD, DATEDIFF, ADD_MONTHS, CONVERT_TIMEZONE…), the string and math ones (LEN,
    /// CHARINDEX, STRTOL, DEXP…), NVL2, the aggregates LISTAGG and MEDIAN, Redshift's integer AVG, the JSON and SUPER
    /// functions (JSON_PARSE, JSON_EXTRACT_PATH_TEXT, IS_VALID_JSON…), the VARBYTE ones (FROM_HEX, TO_VARBYTE…), the
    /// session's last query and COPY IDs, `version()`'s banner, and the settings behind SET, SHOW and SHOW ALL.
    ///
    /// Where a name is PostgreSQL's own with another meaning (AVG, REGEXP_REPLACE, VERSION, CURRENT_SETTING), the
    /// function lives in `pg_standin` and the rewriter calls it there; the others live in `pg_catalog`.
    static let functions = Part(name: "functions", sql: #"""
    CREATE EXTENSION IF NOT EXISTS pgcrypto SCHEMA pg_standin;
    CREATE EXTENSION IF NOT EXISTS fuzzystrmatch SCHEMA pg_standin;
    -- PostgreSQL's page inspection, for the system views' count of the rows a table holds on disk; its functions are
    -- the server superuser's alone.
    CREATE EXTENSION IF NOT EXISTS pageinspect SCHEMA pg_standin;

    -- MARK: Date parts

    -- A Redshift date part (https://docs.aws.amazon.com/redshift/latest/dg/r_Dateparts_for_datetime_functions.html)
    -- as PostgreSQL names it; NULL for one Redshift doesn't have.
    CREATE OR REPLACE FUNCTION pg_standin.date_part_name(part text) RETURNS text
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT CASE lower(btrim(part))
                WHEN 'millennium' THEN 'millennium' WHEN 'millennia' THEN 'millennium' WHEN 'mil' THEN 'millennium' WHEN 'mils' THEN 'millennium'
                WHEN 'century' THEN 'century' WHEN 'centuries' THEN 'century' WHEN 'c' THEN 'century' WHEN 'cent' THEN 'century' WHEN 'cents' THEN 'century'
                WHEN 'decade' THEN 'decade' WHEN 'decades' THEN 'decade' WHEN 'dec' THEN 'decade' WHEN 'decs' THEN 'decade'
                WHEN 'epoch' THEN 'epoch'
                WHEN 'year' THEN 'year' WHEN 'years' THEN 'year' WHEN 'y' THEN 'year' WHEN 'yr' THEN 'year' WHEN 'yrs' THEN 'year'
                WHEN 'quarter' THEN 'quarter' WHEN 'quarters' THEN 'quarter' WHEN 'qtr' THEN 'quarter' WHEN 'qtrs' THEN 'quarter'
                WHEN 'month' THEN 'month' WHEN 'months' THEN 'month' WHEN 'mon' THEN 'month' WHEN 'mons' THEN 'month'
                WHEN 'week' THEN 'week' WHEN 'weeks' THEN 'week' WHEN 'w' THEN 'week'
                WHEN 'dayofweek' THEN 'dow' WHEN 'dow' THEN 'dow' WHEN 'dw' THEN 'dow' WHEN 'weekday' THEN 'dow'
                WHEN 'dayofyear' THEN 'doy' WHEN 'doy' THEN 'doy' WHEN 'dy' THEN 'doy' WHEN 'yearday' THEN 'doy'
                WHEN 'day' THEN 'day' WHEN 'days' THEN 'day' WHEN 'd' THEN 'day'
                WHEN 'hour' THEN 'hour' WHEN 'hours' THEN 'hour' WHEN 'h' THEN 'hour' WHEN 'hr' THEN 'hour' WHEN 'hrs' THEN 'hour'
                WHEN 'minute' THEN 'minute' WHEN 'minutes' THEN 'minute' WHEN 'm' THEN 'minute' WHEN 'min' THEN 'minute' WHEN 'mins' THEN 'minute'
                WHEN 'second' THEN 'second' WHEN 'seconds' THEN 'second' WHEN 's' THEN 'second' WHEN 'sec' THEN 'second' WHEN 'secs' THEN 'second'
                WHEN 'millisecond' THEN 'milliseconds' WHEN 'milliseconds' THEN 'milliseconds' WHEN 'ms' THEN 'milliseconds'
                WHEN 'msec' THEN 'milliseconds' WHEN 'msecs' THEN 'milliseconds' WHEN 'msecond' THEN 'milliseconds'
                WHEN 'mseconds' THEN 'milliseconds' WHEN 'millisec' THEN 'milliseconds' WHEN 'millisecs' THEN 'milliseconds'
                WHEN 'millisecon' THEN 'milliseconds'
                WHEN 'microsecond' THEN 'microseconds' WHEN 'microseconds' THEN 'microseconds' WHEN 'microsec' THEN 'microseconds'
                WHEN 'microsecs' THEN 'microseconds' WHEN 'usecond' THEN 'microseconds' WHEN 'useconds' THEN 'microseconds'
                WHEN 'us' THEN 'microseconds' WHEN 'usec' THEN 'microseconds' WHEN 'usecs' THEN 'microseconds'
                WHEN 'timezone' THEN 'timezone' WHEN 'timezone_hour' THEN 'timezone_hour' WHEN 'timezone_minute' THEN 'timezone_minute'
            END
        $f$;

    -- One unit of a date part as an interval, for DATEADD.
    CREATE OR REPLACE FUNCTION pg_standin.date_part_interval(part text) RETURNS interval
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            unit text := pg_standin.date_part_name(part);
        BEGIN
            RETURN CASE unit
                WHEN 'millennium' THEN interval '1000 years' WHEN 'century' THEN interval '100 years'
                WHEN 'decade' THEN interval '10 years' WHEN 'year' THEN interval '1 year'
                WHEN 'quarter' THEN interval '3 months' WHEN 'month' THEN interval '1 month'
                WHEN 'week' THEN interval '7 days' WHEN 'day' THEN interval '1 day'
                WHEN 'hour' THEN interval '1 hour' WHEN 'minute' THEN interval '1 minute'
                WHEN 'second' THEN interval '1 second' WHEN 'milliseconds' THEN interval '1 millisecond'
                WHEN 'microseconds' THEN interval '1 microsecond'
            END;
            IF unit IS NULL OR unit IN ('dow', 'doy', 'epoch', 'timezone', 'timezone_hour', 'timezone_minute') THEN
                RAISE EXCEPTION 'Invalid DATEADD date part %', part USING ERRCODE = '22023';
            END IF;
        END
        $f$;

    -- MARK: Date and time

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_GETDATE.html: now, to the second, in the session's time zone.
    CREATE OR REPLACE FUNCTION pg_catalog.getdate() RETURNS timestamp without time zone
        LANGUAGE sql STABLE PARALLEL SAFE
        AS $f$ SELECT date_trunc('second', statement_timestamp())::timestamp without time zone $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SYSDATE.html: the transaction's start (the rewriter writes
    -- the bare SYSDATE as sysdate()).
    CREATE OR REPLACE FUNCTION pg_catalog.sysdate() RETURNS timestamp without time zone
        LANGUAGE sql STABLE PARALLEL SAFE
        AS $f$ SELECT transaction_timestamp()::timestamp without time zone $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DATEADD_function.html (the rewriter quotes a bare date part).
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, timestamp without time zone) RETURNS timestamp without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT $3 + $2 * pg_standin.date_part_interval($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, date) RETURNS timestamp without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT $3::timestamp without time zone + $2 * pg_standin.date_part_interval($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, timestamp with time zone) RETURNS timestamp with time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT $3 + $2 * pg_standin.date_part_interval($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, time without time zone) RETURNS time without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT $3 + $2 * pg_standin.date_part_interval($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, time with time zone) RETURNS time with time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT $3 + $2 * pg_standin.date_part_interval($1) $f$;
    -- A quoted literal or a string column reads as a timestamp.
    CREATE OR REPLACE FUNCTION pg_catalog.dateadd(text, bigint, text) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT $3::timestamp without time zone + $2 * pg_standin.date_part_interval($1) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DATEDIFF_function.html: the number of date-part boundaries
    -- crossed from the first value to the second.
    CREATE OR REPLACE FUNCTION pg_catalog.datediff(text, timestamp without time zone, timestamp without time zone) RETURNS bigint
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            unit text := pg_standin.date_part_name($1);
        BEGIN
            RETURN CASE unit
                WHEN 'millennium' THEN floor((extract(year FROM $3) - 1) / 1000) - floor((extract(year FROM $2) - 1) / 1000)
                WHEN 'century' THEN floor((extract(year FROM $3) - 1) / 100) - floor((extract(year FROM $2) - 1) / 100)
                WHEN 'decade' THEN floor(extract(year FROM $3) / 10) - floor(extract(year FROM $2) / 10)
                WHEN 'year' THEN extract(year FROM $3) - extract(year FROM $2)
                WHEN 'quarter' THEN (extract(year FROM $3) * 4 + extract(quarter FROM $3)) - (extract(year FROM $2) * 4 + extract(quarter FROM $2))
                WHEN 'month' THEN (extract(year FROM $3) * 12 + extract(month FROM $3)) - (extract(year FROM $2) * 12 + extract(month FROM $2))
                WHEN 'week' THEN (date_trunc('week', $3)::date - date_trunc('week', $2)::date) / 7
                WHEN 'day' THEN $3::date - $2::date
                WHEN 'hour' THEN floor((extract(epoch FROM date_trunc('hour', $3)) - extract(epoch FROM date_trunc('hour', $2))) / 3600)
                WHEN 'minute' THEN floor((extract(epoch FROM date_trunc('minute', $3)) - extract(epoch FROM date_trunc('minute', $2))) / 60)
                WHEN 'second' THEN floor(extract(epoch FROM date_trunc('second', $3)) - extract(epoch FROM date_trunc('second', $2)))
                WHEN 'milliseconds' THEN floor((extract(epoch FROM date_trunc('milliseconds', $3)) - extract(epoch FROM date_trunc('milliseconds', $2))) * 1000)
                WHEN 'microseconds' THEN floor((extract(epoch FROM $3) - extract(epoch FROM $2)) * 1000000)
            END;
            IF unit IS NULL OR unit IN ('dow', 'doy', 'epoch', 'timezone', 'timezone_hour', 'timezone_minute') THEN
                RAISE EXCEPTION 'Invalid DATEDIFF date part %', $1 USING ERRCODE = '22023';
            END IF;
        END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.datediff(text, date, date) RETURNS bigint
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.datediff($1, $2::timestamp without time zone, $3::timestamp without time zone) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.datediff(text, timestamp with time zone, timestamp with time zone) RETURNS bigint
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.datediff($1, $2::timestamp without time zone, $3::timestamp without time zone) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.datediff(text, time without time zone, time without time zone) RETURNS bigint
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.datediff($1, date '2000-01-01' + $2, date '2000-01-01' + $3) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.datediff(text, text, text) RETURNS bigint
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.datediff($1, $2::timestamp without time zone, $3::timestamp without time zone) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DATE_TRUNC.html: a date truncates to a timestamp.
    CREATE OR REPLACE FUNCTION pg_catalog.date_trunc(text, date) RETURNS timestamp without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT date_trunc(coalesce(pg_standin.date_part_name($1), $1), $2::timestamp without time zone) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DATE_PART_function.html: a DOUBLE PRECISION in a column named
    -- pgdate_part; the rewriter calls DATE_PART this. Seconds keep their fraction ("the complete seconds portion",
    -- r_Dateparts_for_datetime_functions.html); microseconds count the fraction alone, as the DATE_PART page's example
    -- does (789000 in 04:05:06.789), and milliseconds the same way. A string converts to a timestamp.
    CREATE OR REPLACE FUNCTION pg_standin.date_part_value(part text, value anyelement) RETURNS double precision
        LANGUAGE sql STABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT CASE pg_standin.date_part_name(part)
                WHEN 'milliseconds' THEN date_part('milliseconds', value) - trunc(date_part('second', value)) * 1000
                WHEN 'microseconds' THEN date_part('microseconds', value) - trunc(date_part('second', value)) * 1000000
                ELSE date_part(coalesce(pg_standin.date_part_name(part), part), value)
            END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, timestamp without time zone) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, timestamp with time zone) RETURNS double precision
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, date) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2::timestamp without time zone) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, time without time zone) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, time with time zone) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, interval) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pgdate_part(text, text) RETURNS double precision
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.date_part_value($1, $2::timestamp without time zone) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_TRUNC_date.html
    CREATE OR REPLACE FUNCTION pg_catalog.trunc(timestamp without time zone) RETURNS date
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT $1::date $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DATE_PART_YEAR.html
    CREATE OR REPLACE FUNCTION pg_catalog.date_part_year(date) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT extract(year FROM $1)::integer $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_LAST_DAY.html
    CREATE OR REPLACE FUNCTION pg_catalog.last_day(date) RETURNS date
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT (date_trunc('month', $1) + interval '1 month' - interval '1 day')::date $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.last_day(timestamp without time zone) RETURNS date
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.last_day($1::date) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_ADD_MONTHS.html: the last day of a month stays the last day.
    CREATE OR REPLACE FUNCTION pg_catalog.add_months(timestamp without time zone, bigint) RETURNS timestamp without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT CASE WHEN $1::date = pg_catalog.last_day($1::date)
                        THEN pg_catalog.last_day(($1 + $2 * interval '1 month')::date) + $1::time
                        ELSE $1 + $2 * interval '1 month' END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.add_months(date, bigint) RETURNS timestamp without time zone
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.add_months($1::timestamp without time zone, $2) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.add_months(timestamp with time zone, bigint) RETURNS timestamp with time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.add_months($1::timestamp without time zone, $2)::timestamp with time zone $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.add_months(text, bigint) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.add_months($1::timestamp without time zone, $2) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_MONTHS_BETWEEN_function.html: whole months when both days are
    -- the same day of the month or both last days, else a fraction of a 31-day month.
    CREATE OR REPLACE FUNCTION pg_catalog.months_between(date, date) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT CASE
                WHEN extract(day FROM $1) = extract(day FROM $2)
                     OR ($1 = pg_catalog.last_day($1) AND $2 = pg_catalog.last_day($2))
                    THEN ((extract(year FROM $1) - extract(year FROM $2)) * 12 + extract(month FROM $1) - extract(month FROM $2))::double precision
                ELSE ((extract(year FROM $1) - extract(year FROM $2)) * 12 + extract(month FROM $1) - extract(month FROM $2)
                      + (extract(day FROM $1) - extract(day FROM $2)) / 31.0)::double precision
            END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.months_between(timestamp without time zone, timestamp without time zone) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.months_between($1::date, $2::date) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_NEXT_DAY.html: the first given weekday after the date.
    CREATE OR REPLACE FUNCTION pg_catalog.next_day(date, text) RETURNS date
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            wanted integer;
            name text := lower(btrim($2));
        BEGIN
            SELECT d INTO wanted FROM (VALUES (0, 'sunday'), (1, 'monday'), (2, 'tuesday'), (3, 'wednesday'), (4, 'thursday'),
                                              (5, 'friday'), (6, 'saturday')) AS days(d, full_name)
             WHERE length(name) >= 2 AND starts_with(full_name, name);
            IF wanted IS NULL THEN
                RAISE EXCEPTION 'Invalid day of the week: %', $2 USING ERRCODE = '22023';
            END IF;
            RETURN $1 + (((wanted - extract(dow FROM $1)::integer) + 6) % 7 + 1);
        END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.next_day(timestamp without time zone, text) RETURNS date
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.next_day($1::date, $2) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/CONVERT_TIMEZONE.html: from a zone (UTC when left out) to
    -- another.
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, text, timestamp without time zone) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT ($3 AT TIME ZONE $1) AT TIME ZONE $2 $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, text, text) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.convert_timezone($1, $2, $3::timestamp without time zone) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, text, timestamp with time zone) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT $3 AT TIME ZONE $2 $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, timestamp without time zone) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT ($2 AT TIME ZONE 'UTC') AT TIME ZONE $1 $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, text) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.convert_timezone($1, $2::timestamp without time zone) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.convert_timezone(text, timestamp with time zone) RETURNS timestamp without time zone
        LANGUAGE sql STABLE STRICT PARALLEL SAFE AS $f$ SELECT $2 AT TIME ZONE $1 $f$;

    -- MARK: Strings

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_LEN.html: characters, a CHAR's trailing blanks not counted.
    CREATE OR REPLACE FUNCTION pg_catalog.len(text) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT length($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.len(character) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT length($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.len(pg_catalog.varbyte) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT length(pg_catalog.textin(pg_catalog.varbyte_out($1))) / 2 $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.textlen(text) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT length($1) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CHARINDEX.html
    CREATE OR REPLACE FUNCTION pg_catalog.charindex(text, text) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT strpos($2, $1) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_OCTETINDEX.html: the byte position.
    CREATE OR REPLACE FUNCTION pg_catalog.octetindex(text, text) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT CASE WHEN strpos($2, $1) = 0 THEN 0 ELSE octet_length(left($2, strpos($2, $1) - 1)) + 1 END $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_REPLICATE.html
    CREATE OR REPLACE FUNCTION pg_catalog.replicate(text, integer) RETURNS text
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT repeat($1, $2) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_STRTOL.html: a number written in a base from 2 to 36.
    CREATE OR REPLACE FUNCTION pg_catalog.strtol(text, integer) RETURNS bigint
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            digits text := lower(btrim($1));
            negative boolean := false;
            result bigint := 0;
            digit integer;
            character text;
        BEGIN
            IF $2 < 2 OR $2 > 36 THEN
                RAISE EXCEPTION 'Invalid base %', $2 USING ERRCODE = '22023';
            END IF;
            IF starts_with(digits, '-') THEN negative := true; digits := substr(digits, 2);
            ELSIF starts_with(digits, '+') THEN digits := substr(digits, 2);
            END IF;
            IF $2 = 16 AND starts_with(digits, '0x') THEN digits := substr(digits, 3); END IF;
            FOREACH character IN ARRAY regexp_split_to_array(digits, '') LOOP
                digit := strpos('0123456789abcdefghijklmnopqrstuvwxyz', character) - 1;
                EXIT WHEN digit < 0 OR digit >= $2;
                result := result * $2 + digit;
            END LOOP;
            RETURN CASE WHEN negative THEN -result ELSE result END;
        END
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_SHA1.html and r_SHA2.html
    CREATE OR REPLACE FUNCTION pg_catalog.func_sha1(text) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT encode(pg_standin.digest(convert_to($1, 'UTF8'), 'sha1'), 'hex') $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.sha1(text) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.func_sha1($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.sha2(text, integer) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT encode(CASE $2 WHEN 0 THEN sha256(convert_to($1, 'UTF8')) WHEN 256 THEN sha256(convert_to($1, 'UTF8'))
                                  WHEN 224 THEN sha224(convert_to($1, 'UTF8')) WHEN 384 THEN sha384(convert_to($1, 'UTF8'))
                                  WHEN 512 THEN sha512(convert_to($1, 'UTF8')) END, 'hex')
        $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/SOUNDEX.html and DIFFERENCE.html
    CREATE OR REPLACE FUNCTION pg_catalog.soundex(text) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.soundex($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.difference(text, text) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.difference($1, $2) $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/REGEXP_REPLACE.html: every match is replaced, from an optional
    -- position, with parameters c (case-sensitive), i (case-insensitive) and p (the PCRE dialect).
    CREATE OR REPLACE FUNCTION pg_standin.regexp_replace(source text, pattern text, replacement text DEFAULT '',
                                                         start_position integer DEFAULT 1, parameters text DEFAULT 'c') RETURNS text
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT pg_catalog.regexp_replace(source, pattern, replacement, start_position, 0,
                                             CASE WHEN strpos(parameters, 'i') > 0 THEN 'i' ELSE 'c' END)
        $f$;

    -- MARK: Math

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_DEXP.html, r_DLOG1.html and r_DLOG10.html
    CREATE OR REPLACE FUNCTION pg_catalog.dexp(double precision) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT exp($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dlog1(double precision) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT ln($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.dlog10(double precision) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT log($1) $f$;

    -- MARK: Conditionals

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_NVL2.html (NVL and DECODE are rewritten to COALESCE and CASE).
    CREATE OR REPLACE FUNCTION pg_catalog.nvl2(anyelement, anycompatible, anycompatible) RETURNS anycompatible
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $1 IS NOT NULL THEN $2 ELSE $3 END $f$;

    -- MARK: Aggregates

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_LISTAGG.html: the rewriter moves WITHIN GROUP (ORDER BY …)
    -- into the call.
    CREATE OR REPLACE FUNCTION pg_standin.listagg_step(state text, value text, delimiter text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT CASE WHEN value IS NULL THEN state WHEN state IS NULL THEN value ELSE state || coalesce(delimiter, '') || value END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.listagg_step(state text, value text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.listagg_step(state, value, '') $f$;
    CREATE OR REPLACE FUNCTION pg_standin.listagg_final(state text) RETURNS character varying
        LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
        AS $f$
        BEGIN
            IF octet_length(state) > 65535 THEN
                RAISE EXCEPTION 'Result size exceeds LISTAGG limit' USING ERRCODE = '22001';
            END IF;
            RETURN state;
        END
        $f$;
    CREATE OR REPLACE AGGREGATE pg_catalog.listagg(text, text) (SFUNC = pg_standin.listagg_step, STYPE = text, FINALFUNC = pg_standin.listagg_final);
    CREATE OR REPLACE AGGREGATE pg_catalog.listagg(text) (SFUNC = pg_standin.listagg_step, STYPE = text, FINALFUNC = pg_standin.listagg_final);

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_MEDIAN.html: integers and decimals give DECIMAL, floats DOUBLE
    -- PRECISION, dates and timestamps their own type; NULLs are left out. An odd count gives the middle value as it is;
    -- an even count the mean of the two middle values, exactly (the docs' 1.5 and 2 for integers).
    CREATE OR REPLACE FUNCTION pg_standin.median_numeric(inputs numeric[]) RETURNS numeric
        LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
        AS $f$
        DECLARE
            sorted numeric[];
            total integer;
            low numeric;
            high numeric;
            mean numeric;
            input_scale integer;
        BEGIN
            SELECT array_agg(v ORDER BY v) INTO sorted FROM unnest(inputs) AS v WHERE v IS NOT NULL;
            total := coalesce(cardinality(sorted), 0);
            IF total = 0 THEN
                RETURN NULL;
            ELSIF total % 2 = 1 THEN
                RETURN sorted[(total + 1) / 2];
            END IF;
            low := sorted[total / 2];
            high := sorted[total / 2 + 1];
            input_scale := greatest(scale(low), scale(high));
            mean := round((low + high) / 2, input_scale + 1);
            RETURN CASE WHEN scale(trim_scale(mean)) <= input_scale THEN round(mean, input_scale) ELSE mean END;
        END
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_double(inputs double precision[]) RETURNS double precision
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY v) FROM unnest(inputs) AS v WHERE v IS NOT NULL $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_timestamp(inputs timestamp[]) RETURNS timestamp
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            WITH sorted AS (SELECT array_agg(v ORDER BY v) AS ordered FROM unnest(inputs) AS v WHERE v IS NOT NULL)
            SELECT CASE WHEN cardinality(ordered) % 2 = 1 THEN ordered[(cardinality(ordered) + 1) / 2]
                        ELSE ordered[cardinality(ordered) / 2] + (ordered[cardinality(ordered) / 2 + 1] - ordered[cardinality(ordered) / 2]) / 2 END
              FROM sorted
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_timestamptz(inputs timestamptz[]) RETURNS timestamptz
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            WITH sorted AS (SELECT array_agg(v ORDER BY v) AS ordered FROM unnest(inputs) AS v WHERE v IS NOT NULL)
            SELECT CASE WHEN cardinality(ordered) % 2 = 1 THEN ordered[(cardinality(ordered) + 1) / 2]
                        ELSE ordered[cardinality(ordered) / 2] + (ordered[cardinality(ordered) / 2 + 1] - ordered[cardinality(ordered) / 2]) / 2 END
              FROM sorted
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_date(inputs timestamp[]) RETURNS date
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.median_timestamp(inputs)::date $f$;
    -- An aggregate's step takes its input type exactly, so each input type has its own.
    CREATE OR REPLACE FUNCTION pg_standin.median_step(numeric[], numeric) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(numeric[], bigint) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2::numeric) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(numeric[], integer) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2::numeric) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(numeric[], smallint) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2::numeric) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(double precision[], double precision) RETURNS double precision[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(double precision[], real) RETURNS double precision[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2::double precision) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(timestamp[], timestamp) RETURNS timestamp[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(timestamp[], date) RETURNS timestamp[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2::timestamp) END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.median_step(timestamptz[], timestamptz) RETURNS timestamptz[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE array_append($1, $2) END $f$;
    CREATE OR REPLACE AGGREGATE pg_catalog.median(numeric) (SFUNC = pg_standin.median_step, STYPE = numeric[], FINALFUNC = pg_standin.median_numeric, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(bigint) (SFUNC = pg_standin.median_step, STYPE = numeric[], FINALFUNC = pg_standin.median_numeric, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(integer) (SFUNC = pg_standin.median_step, STYPE = numeric[], FINALFUNC = pg_standin.median_numeric, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(smallint) (SFUNC = pg_standin.median_step, STYPE = numeric[], FINALFUNC = pg_standin.median_numeric, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(double precision) (SFUNC = pg_standin.median_step, STYPE = double precision[], FINALFUNC = pg_standin.median_double, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(real) (SFUNC = pg_standin.median_step, STYPE = double precision[], FINALFUNC = pg_standin.median_double, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(timestamp) (SFUNC = pg_standin.median_step, STYPE = timestamp[], FINALFUNC = pg_standin.median_timestamp, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(date) (SFUNC = pg_standin.median_step, STYPE = timestamp[], FINALFUNC = pg_standin.median_date, INITCOND = '{}');
    CREATE OR REPLACE AGGREGATE pg_catalog.median(timestamptz) (SFUNC = pg_standin.median_step, STYPE = timestamptz[], FINALFUNC = pg_standin.median_timestamptz, INITCOND = '{}');

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_AVG.html: integers average to a BIGINT, the fraction dropped;
    -- a DECIMAL's average keeps the argument's scale ("an AVG of a DEC(5,2) column returns a DEC(38,2)"), the digits
    -- past it dropped as for integers; floats give DOUBLE PRECISION. The rewriter calls this AVG.
    CREATE OR REPLACE FUNCTION pg_standin.average_step(numeric[], bigint) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE ARRAY[$1[1] + 1, $1[2] + $2] END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.average_step(numeric[], integer) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE ARRAY[$1[1] + 1, $1[2] + $2] END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.average_step(numeric[], smallint) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE ARRAY[$1[1] + 1, $1[2] + $2] END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.average_step(numeric[], numeric) RETURNS numeric[]
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT CASE WHEN $2 IS NULL THEN $1 ELSE ARRAY[$1[1] + 1, $1[2] + $2, greatest($1[3], scale($2))] END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.average_integer(numeric[]) RETURNS bigint
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $1[1] = 0 THEN NULL ELSE trunc($1[2] / $1[1])::bigint END $f$;
    CREATE OR REPLACE FUNCTION pg_standin.average_decimal(numeric[]) RETURNS numeric
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT CASE WHEN $1[1] = 0 THEN NULL ELSE trunc($1[2] / $1[1], $1[3]::integer) END $f$;
    CREATE OR REPLACE AGGREGATE pg_standin.avg(smallint) (SFUNC = pg_standin.average_step, STYPE = numeric[], FINALFUNC = pg_standin.average_integer, INITCOND = '{0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(integer) (SFUNC = pg_standin.average_step, STYPE = numeric[], FINALFUNC = pg_standin.average_integer, INITCOND = '{0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(bigint) (SFUNC = pg_standin.average_step, STYPE = numeric[], FINALFUNC = pg_standin.average_integer, INITCOND = '{0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(numeric) (SFUNC = pg_standin.average_step, STYPE = numeric[], FINALFUNC = pg_standin.average_decimal, INITCOND = '{0,0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(double precision) (SFUNC = float8_accum, STYPE = double precision[], FINALFUNC = float8_avg, COMBINEFUNC = float8_combine, INITCOND = '{0,0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(real) (SFUNC = float4_accum, STYPE = double precision[], FINALFUNC = float8_avg, COMBINEFUNC = float8_combine, INITCOND = '{0,0,0}');
    CREATE OR REPLACE AGGREGATE pg_standin.avg(interval) (SFUNC = interval_avg_accum, STYPE = internal, FINALFUNC = interval_avg, COMBINEFUNC = interval_avg_combine, SERIALFUNC = interval_avg_serialize, DESERIALFUNC = interval_avg_deserialize);

    -- MARK: JSON and SUPER

    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_PARSE.html
    CREATE OR REPLACE FUNCTION pg_catalog.json_parse(text) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json($1::json) $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/CAN_JSON_PARSE.html
    CREATE OR REPLACE FUNCTION pg_catalog.can_json_parse(text) RETURNS boolean
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        BEGIN
            PERFORM $1::json;
            RETURN true;
        EXCEPTION WHEN invalid_text_representation THEN
            RETURN false;
        END
        $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_SERIALIZE.html
    CREATE OR REPLACE FUNCTION pg_catalog.json_serialize(pg_catalog.super) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.textin(pg_catalog.super_out($1))::character varying $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_serialize_to_varbyte(pg_catalog.super) RETURNS pg_catalog.varbyte
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.varbyte_from_text(pg_catalog.textin(pg_catalog.super_out($1))) $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_TYPEOF.html
    CREATE OR REPLACE FUNCTION pg_catalog.json_typeof(pg_catalog.super) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1))::character varying $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/IS_VALID_JSON.html and IS_VALID_JSON_ARRAY.html
    CREATE OR REPLACE FUNCTION pg_catalog.is_valid_json(text) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.can_json_parse($1) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_valid_json_array(text) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.can_json_parse($1) AND json_typeof($1::json) = 'array' $f$;

    -- A JSON string's text, or NULL (with null_if_invalid) or an error when it isn't JSON.
    CREATE OR REPLACE FUNCTION pg_standin.json_or_null(text, boolean) RETURNS json
        LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
        AS $f$
        BEGIN
            RETURN $1::json;
        EXCEPTION WHEN invalid_text_representation THEN
            IF $2 THEN
                RETURN NULL;
            END IF;
            RAISE EXCEPTION 'JSON parsing error' USING ERRCODE = '22P02';
        END
        $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_EXTRACT_PATH_TEXT.html: an empty string when the path
    -- isn't there; a trailing true means NULL instead of an error for text that isn't JSON.
    CREATE OR REPLACE FUNCTION pg_standin.json_path_text(document text, path text[], null_if_invalid boolean) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT CASE WHEN j IS NULL THEN NULL
                        ELSE coalesce(CASE WHEN json_typeof(j #> path) IN ('object', 'array') THEN (j #> path)::text ELSE j #>> path END, '') END
              FROM pg_standin.json_or_null(document, null_if_invalid) AS j
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_path_text(text, VARIADIC text[]) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.json_path_text($1, $2, false) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_path_text(text, text, boolean) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.json_path_text($1, ARRAY[$2], $3) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_path_text(text, text, text, boolean) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.json_path_text($1, ARRAY[$2, $3], $4) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_path_text(text, text, text, text, boolean) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.json_path_text($1, ARRAY[$2, $3, $4], $5) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_path_text(text, text, text, text, text, boolean) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.json_path_text($1, ARRAY[$2, $3, $4, $5], $6) $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_EXTRACT_ARRAY_ELEMENT_TEXT.html
    CREATE OR REPLACE FUNCTION pg_catalog.json_extract_array_element_text(text, integer, boolean DEFAULT false) RETURNS character varying
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT CASE WHEN j IS NULL OR json_typeof(j) <> 'array' THEN NULL
                        WHEN $2 < 0 OR $2 >= json_array_length(j) THEN ''
                        WHEN json_typeof(j -> $2) IN ('object', 'array') THEN (j -> $2)::text
                        ELSE coalesce(j ->> $2, '') END
              FROM pg_standin.json_or_null($1, $3) AS j
        $f$;
    -- https://docs.aws.amazon.com/redshift/latest/dg/JSON_ARRAY_LENGTH.html
    CREATE OR REPLACE FUNCTION pg_catalog.json_array_length(text, boolean DEFAULT false) RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$ SELECT CASE WHEN json_typeof(j) = 'array' THEN json_array_length(j) END FROM pg_standin.json_or_null($1, $2) AS j $f$;

    -- SUPER's type tests (https://docs.aws.amazon.com/redshift/latest/dg/c_Type_Info_Functions.html).
    CREATE OR REPLACE FUNCTION pg_catalog.is_array(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) = 'array' $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_object(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) = 'object' $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_scalar(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) IN ('string', 'number', 'boolean') $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_varchar(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) = 'string' $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_char(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) = 'string' $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_boolean(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT json_typeof(pg_standin.super_json($1)) = 'boolean' $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_integer(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT json_typeof(j) = 'number' AND j::text ~ '^-?[0-9]+$' AND (j::text)::numeric BETWEEN -2147483648 AND 2147483647 FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_smallint(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT json_typeof(j) = 'number' AND j::text ~ '^-?[0-9]+$' AND (j::text)::numeric BETWEEN -32768 AND 32767 FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_bigint(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT json_typeof(j) = 'number' AND j::text ~ '^-?[0-9]+$' AND (j::text)::numeric BETWEEN -9223372036854775808 AND 9223372036854775807 FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_decimal(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT json_typeof(j) = 'number' AND j::text ~ '^-?[0-9]+[.][0-9]+$' FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.is_float(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT json_typeof(j) = 'number' AND j::text ~ '[eE]' FROM pg_standin.super_json($1) AS j $f$;

    -- SUPER arrays (https://docs.aws.amazon.com/redshift/latest/dg/c_Array_Functions.html); the rewriter calls
    -- ARRAY(…) super_array.
    CREATE OR REPLACE FUNCTION pg_standin.super_array(VARIADIC anycompatiblearray) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    -- ARRAY(…) in a column named array (https://docs.aws.amazon.com/redshift/latest/dg/r_array.html), each value made
    -- SUPER by super_value, so values of different types mix ("The arguments don't need to be of the same data type"):
    -- a SUPER value goes in as it is, a string (a quoted literal too) as a string, a NULL as null, and a date or time is
    -- refused, which Redshift doesn't cast to SUPER either. ARRAY() is an empty array.
    CREATE OR REPLACE FUNCTION pg_standin.super_value(value anycompatible) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1::pg_catalog.super $f$;
    CREATE OR REPLACE FUNCTION pg_standin."array"(VARIADIC elements pg_catalog.super[]) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            SELECT pg_standin.super_from_json(coalesce(json_agg(coalesce(pg_standin.super_json(e.value), 'null'::json) ORDER BY e.place), '[]'::json))
              FROM unnest(elements) WITH ORDINALITY AS e(value, place)
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin."array"() RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json('[]'::json) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.get_array_length(pg_catalog.super) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT CASE WHEN json_typeof(j) = 'array' THEN json_array_length(j) END FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.array_concat(pg_catalog.super, pg_catalog.super) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT pg_standin.super_from_json(to_json(array(SELECT json_array_elements(pg_standin.super_json($1))
                                                                 UNION ALL SELECT json_array_elements(pg_standin.super_json($2))))) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.split_to_array(text, text DEFAULT ',') RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json(string_to_array($1, $2))) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.subarray(pg_catalog.super, integer, integer) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT pg_standin.super_from_json(coalesce(json_agg(e.value ORDER BY e.n), '[]'::json))
              FROM json_array_elements(pg_standin.super_json($1)) WITH ORDINALITY AS e(value, n)
             WHERE e.n > $2 AND e.n <= $2 + $3
        $f$;

    -- MARK: VARBYTE

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_FROM_HEX.html, r_TO_HEX.html, r_FROM_VARBYTE.html and
    -- r_TO_VARBYTE.html
    CREATE OR REPLACE FUNCTION pg_catalog.from_hex(text) RETURNS pg_catalog.varbyte
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.varbyte_in(pg_catalog.textout(encode(decode($1, 'hex'), 'hex'))) $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.to_hex(pg_catalog.varbyte) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.textin(pg_catalog.varbyte_out($1))::character varying $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.to_varbyte(text, text) RETURNS pg_catalog.varbyte
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            bytes bytea;
        BEGIN
            bytes := CASE lower($2)
                WHEN 'hex' THEN decode($1, 'hex')
                WHEN 'base64' THEN decode($1, 'base64')
                WHEN 'utf8' THEN convert_to($1, 'UTF8')
                WHEN 'utf-8' THEN convert_to($1, 'UTF8')
                WHEN 'binary' THEN (SELECT decode(string_agg(lpad(to_hex(sum_bits), 2, '0'), '' ORDER BY n), 'hex')
                                      FROM (SELECT n, sum(CASE WHEN substr(lpad($1, ((length($1) + 7) / 8) * 8, '0'), (n - 1) * 8 + b, 1) = '1'
                                                               THEN 1 << (8 - b) ELSE 0 END) AS sum_bits
                                              FROM generate_series(1, (length($1) + 7) / 8) AS n, generate_series(1, 8) AS b
                                             GROUP BY n) AS octets)
            END;
            IF bytes IS NULL THEN
                RAISE EXCEPTION 'Invalid format %', $2 USING ERRCODE = '22023';
            END IF;
            RETURN pg_catalog.varbyte_in(pg_catalog.textout(encode(bytes, 'hex')));
        END
        $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.from_varbyte(pg_catalog.varbyte, text) RETURNS character varying
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            bytes bytea := pg_standin.varbyte_bytes($1);
        BEGIN
            RETURN CASE lower($2)
                WHEN 'hex' THEN encode(bytes, 'hex')
                WHEN 'base64' THEN replace(encode(bytes, 'base64'), chr(10), '')
                WHEN 'utf8' THEN convert_from(bytes, 'UTF8')
                WHEN 'utf-8' THEN convert_from(bytes, 'UTF8')
                WHEN 'binary' THEN (SELECT string_agg(lpad((get_byte(bytes, i))::bit(8)::text, 8, '0'), '' ORDER BY i)
                                      FROM generate_series(0, length(bytes) - 1) AS i)
            END;
        END
        $f$;

    -- MARK: The session

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_CURRENT_USER_ID.html (the rewriter writes the bare
    -- CURRENT_USER_ID as current_user_id()).
    CREATE OR REPLACE FUNCTION pg_catalog.current_user_id() RETURNS integer
        LANGUAGE sql STABLE PARALLEL SAFE AS $f$ SELECT oid::integer FROM pg_catalog.pg_roles WHERE rolname = current_user $f$;

    -- The session's last query, COPY and UNLOAD, which the front knows: the rewriter passes the value in, so the
    -- column keeps the function's name (https://docs.aws.amazon.com/redshift/latest/dg/PG_LAST_QUERY_ID.html,
    -- LAST_USER_QUERY_ID.html, PG_LAST_COPY_ID.html, PG_LAST_COPY_COUNT.html, PG_LAST_UNLOAD_ID.html,
    -- PG_LAST_UNLOAD_COUNT.html).
    CREATE OR REPLACE FUNCTION pg_catalog.pg_last_query_id(bigint) RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1::integer $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.last_user_query_id(bigint) RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1::integer $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pg_last_copy_id(bigint) RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1::integer $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pg_last_copy_count(bigint) RETURNS bigint
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1 $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pg_last_unload_id(bigint) RETURNS integer
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1::integer $f$;
    CREATE OR REPLACE FUNCTION pg_catalog.pg_last_unload_count(bigint) RETURNS bigint
        LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $f$ SELECT $1 $f$;

    -- https://docs.aws.amazon.com/redshift/latest/dg/r_VERSION.html
    CREATE OR REPLACE FUNCTION pg_standin.version() RETURNS text
        LANGUAGE sql STABLE PARALLEL SAFE
        AS $f$
            SELECT 'PostgreSQL 8.0.2 on i686-pc-linux-gnu, compiled by GCC gcc (GCC) 3.4.2 20041017 (Red Hat 3.4.2-6.fc3), Redshift '
                   || coalesce(pg_standin.cluster_setting('build'), '1.0.12103')
        $f$;

    -- MARK: Settings

    -- Redshift's configuration parameters (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_ConfigurationRef.html)
    -- with their defaults and where the session keeps them: PostgreSQL's own for the ones it has, pg_standin.<name>
    -- for the others.
    CREATE OR REPLACE FUNCTION pg_standin.parameters()
        RETURNS TABLE (name text, default_value text, native boolean)
        LANGUAGE sql IMMUTABLE PARALLEL SAFE
        AS $f$
            VALUES ('analyze_threshold_percent', '10', false),
                   ('cast_super_null_on_error', 'off', false),
                   ('datestyle', 'ISO, MDY', true),
                   ('default_geometry_encoding', '2', false),
                   ('describe_field_name_in_uppercase', 'off', false),
                   ('downcase_delimited_identifier', 'on', false),
                   ('enable_case_sensitive_identifier', 'off', false),
                   ('enable_case_sensitive_super_attribute', 'off', false),
                   ('enable_numeric_rounding', 'on', false),
                   ('enable_result_cache_for_session', 'on', false),
                   ('enable_vacuum_boost', 'off', false),
                   ('error_on_nondeterministic_update', 'off', false),
                   ('extra_float_digits', '0', true),
                   ('json_parse_dedupe_duplicates', 'off', false),
                   ('json_parse_truncate_strings', 'off', false),
                   ('max_concurrency_scaling_clusters', '1', false),
                   ('mv_enable_aqmv_for_session', 'on', false),
                   ('navigate_super_null_on_error', 'on', false),
                   ('parse_super_null_on_error', 'off', false),
                   ('query_group', 'unset', false),
                   ('search_path', '$user, public', true),
                   ('spectrum_query_maxerror', '-1', false),
                   ('statement_timeout', '0', true),
                   ('stored_proc_log_min_messages', 'notice', false),
                   ('timezone', 'UTC', true),
                   ('use_fips_ssl', 'off', false),
                   ('wlm_query_slot_count', '1', false)
        $f$;

    -- A parameter's value in this session, as SHOW gives it. A name Redshift doesn't have is PostgreSQL 8.0's error.
    CREATE OR REPLACE FUNCTION pg_standin.show_setting(setting_name text) RETURNS text
        LANGUAGE plpgsql STABLE
        AS $f$
        DECLARE
            parameter record;
        BEGIN
            SELECT * INTO parameter FROM pg_standin.parameters() AS p WHERE p.name = lower(setting_name);
            IF NOT FOUND THEN
                RAISE EXCEPTION USING ERRCODE = '42704',
                    MESSAGE = format('unrecognized configuration parameter "%s"', lower(setting_name));
            END IF;
            RETURN CASE
                WHEN parameter.name = 'statement_timeout' THEN
                    (SELECT setting FROM pg_catalog.pg_settings WHERE name = 'statement_timeout')
                WHEN parameter.name = 'search_path' THEN replace(current_setting('search_path'), '"', '')
                WHEN parameter.native THEN current_setting(parameter.name)
                ELSE coalesce(nullif(current_setting('pg_standin.' || parameter.name, true), ''), parameter.default_value)
            END;
        END
        $f$;

    -- SHOW ALL (https://docs.aws.amazon.com/redshift/latest/dg/r_SHOW.html).
    CREATE OR REPLACE FUNCTION pg_standin.show_all() RETURNS TABLE (name character varying, setting character varying)
        LANGUAGE sql STABLE
        AS $f$ SELECT p.name::character varying, pg_standin.show_setting(p.name)::character varying FROM pg_standin.parameters() AS p ORDER BY p.name $f$;

    -- current_setting() for Redshift's parameters, and the documented refusal of server_version to a regular user.
    CREATE OR REPLACE FUNCTION pg_standin.current_setting(setting_name text) RETURNS text
        LANGUAGE plpgsql STABLE
        AS $f$
        BEGIN
            IF lower(setting_name) IN ('server_version', 'server_version_num') THEN
                IF NOT pg_standin.is_superuser(current_user) THEN
                    RAISE EXCEPTION 'must be superuser to examine "%"', lower(setting_name) USING ERRCODE = '42501';
                END IF;
                RETURN CASE lower(setting_name) WHEN 'server_version' THEN '8.0.2' ELSE '80002' END;
            END IF;
            IF EXISTS (SELECT FROM pg_standin.parameters() p WHERE p.name = lower(setting_name)) THEN
                RETURN pg_standin.show_setting(setting_name);
            END IF;
            RETURN pg_catalog.current_setting(setting_name);
        END
        $f$;
    """#)
}
