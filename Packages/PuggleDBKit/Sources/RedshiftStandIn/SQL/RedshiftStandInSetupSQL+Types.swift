extension RedshiftStandInSetupSQL {
    /// Redshift's own types, each a real base type in `pg_catalog` with its own OID (the front reports Redshift's:
    /// SUPER 4000, VARBYTE 6551, GEOMETRY 3000, GEOGRAPHY 3001, HLLSKETCH 2935). All keep their text form as text:
    /// - SUPER holds its value as compact JSON (`{"a":1}`, `"abc"`, `5`), as Redshift prints it
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/r_SUPER_type.html);
    /// - VARBYTE holds lower-case hex digits, as Redshift prints it, and takes a length (`varbyte(64000)`)
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/r_VARBYTE_type.html);
    /// - GEOMETRY and GEOGRAPHY hold upper-case hex EWKB, as Redshift prints them
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/geospatial-overview.html), and GEOMETRYHEX (OID 3999) is the
    ///   same text under the name Redshift reports for hex geometry;
    /// - HLLSKETCH holds the sketch's JSON text
    ///   (https://docs.aws.amazon.com/redshift/latest/dg/r_HLLSKTECH_type.html).
    /// SUPER and VARBYTE compare byte by byte, so they can be sorted, grouped and joined.
    static let types = Part(name: "types", sql: #"""
    DO $types$
    DECLARE
        type_name text;
    BEGIN
        FOREACH type_name IN ARRAY ARRAY['super', 'varbyte', 'geometry', 'geography', 'geometryhex', 'hllsketch'] LOOP
            CONTINUE WHEN to_regtype('pg_catalog.' || type_name) IS NOT NULL;
            EXECUTE format('CREATE TYPE pg_catalog.%I', type_name);
            EXECUTE format('CREATE FUNCTION pg_catalog.%I(cstring) RETURNS pg_catalog.%I LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS %L',
                           type_name || '_in', type_name, 'textin');
            EXECUTE format('CREATE FUNCTION pg_catalog.%I(pg_catalog.%I) RETURNS cstring LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS %L',
                           type_name || '_out', type_name, 'textout');
            EXECUTE format('CREATE FUNCTION pg_catalog.%I(internal) RETURNS pg_catalog.%I LANGUAGE internal STABLE STRICT PARALLEL SAFE AS %L',
                           type_name || '_recv', type_name, 'textrecv');
            EXECUTE format('CREATE FUNCTION pg_catalog.%I(pg_catalog.%I) RETURNS bytea LANGUAGE internal STABLE STRICT PARALLEL SAFE AS %L',
                           type_name || '_send', type_name, 'textsend');
            EXECUTE format('CREATE TYPE pg_catalog.%I (INPUT = pg_catalog.%I, OUTPUT = pg_catalog.%I, RECEIVE = pg_catalog.%I, '
                           'SEND = pg_catalog.%I, %s INTERNALLENGTH = VARIABLE, STORAGE = extended, ALIGNMENT = int4, CATEGORY = %L)',
                           type_name, type_name || '_in', type_name || '_out', type_name || '_recv', type_name || '_send',
                           CASE WHEN type_name = 'varbyte'
                                THEN 'TYPMOD_IN = pg_catalog.varchartypmodin, TYPMOD_OUT = pg_catalog.varchartypmodout,' ELSE '' END,
                           'U');
        END LOOP;
    END
    $types$;

    -- Byte-by-byte comparison for SUPER and VARBYTE.
    CREATE OR REPLACE FUNCTION pg_catalog.super_eq(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteaeq';
    CREATE OR REPLACE FUNCTION pg_catalog.super_ne(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteane';
    CREATE OR REPLACE FUNCTION pg_catalog.super_lt(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'bytealt';
    CREATE OR REPLACE FUNCTION pg_catalog.super_le(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteale';
    CREATE OR REPLACE FUNCTION pg_catalog.super_gt(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteagt';
    CREATE OR REPLACE FUNCTION pg_catalog.super_ge(pg_catalog.super, pg_catalog.super) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteage';
    CREATE OR REPLACE FUNCTION pg_catalog.super_cmp(pg_catalog.super, pg_catalog.super) RETURNS integer LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteacmp';
    CREATE OR REPLACE FUNCTION pg_catalog.super_hash(pg_catalog.super) RETURNS integer LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'hashvarlena';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_eq(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteaeq';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_ne(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteane';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_lt(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'bytealt';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_le(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteale';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_gt(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteagt';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_ge(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS boolean LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteage';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_cmp(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS integer LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'byteacmp';
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_hash(pg_catalog.varbyte) RETURNS integer LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'hashvarlena';
    -- VARBYTE || VARBYTE: hex digits run on.
    CREATE OR REPLACE FUNCTION pg_catalog.varbyte_concat(pg_catalog.varbyte, pg_catalog.varbyte) RETURNS pg_catalog.varbyte LANGUAGE internal IMMUTABLE STRICT PARALLEL SAFE AS 'textcat';

    DO $operators$
    DECLARE
        type_name text;
        spec record;
    BEGIN
        FOREACH type_name IN ARRAY ARRAY['super', 'varbyte'] LOOP
            FOR spec IN SELECT * FROM (VALUES
                    ('=', 'eq', '=', '<>', 'eqsel', 'eqjoinsel', ', HASHES, MERGES'),
                    ('<>', 'ne', '<>', '=', 'neqsel', 'neqjoinsel', ''),
                    ('<', 'lt', '>', '>=', 'scalarltsel', 'scalarltjoinsel', ''),
                    ('<=', 'le', '>=', '>', 'scalarlesel', 'scalarlejoinsel', ''),
                    ('>', 'gt', '<', '<=', 'scalargtsel', 'scalargtjoinsel', ''),
                    ('>=', 'ge', '<=', '<', 'scalargesel', 'scalargejoinsel', '')) AS s(op, fn, commutator, negator, restrict, joinsel, extra) LOOP
                CONTINUE WHEN EXISTS (SELECT FROM pg_operator
                                       WHERE oprname = spec.op AND oprnamespace = 'pg_catalog'::regnamespace
                                         AND oprleft = ('pg_catalog.' || type_name)::regtype
                                         AND oprright = ('pg_catalog.' || type_name)::regtype
                                         AND oprcode <> 0);
                EXECUTE format('CREATE OPERATOR pg_catalog.%s (LEFTARG = pg_catalog.%I, RIGHTARG = pg_catalog.%I, FUNCTION = pg_catalog.%I, '
                               'COMMUTATOR = OPERATOR(pg_catalog.%s), NEGATOR = OPERATOR(pg_catalog.%s), RESTRICT = %s, JOIN = %s%s)',
                               spec.op, type_name, type_name, type_name || '_' || spec.fn, spec.commutator, spec.negator,
                               spec.restrict, spec.joinsel, spec.extra);
            END LOOP;
            IF NOT EXISTS (SELECT FROM pg_opclass WHERE opcname = type_name || '_ops' AND opcmethod = (SELECT oid FROM pg_am WHERE amname = 'btree')) THEN
                EXECUTE format('CREATE OPERATOR CLASS pg_catalog.%I DEFAULT FOR TYPE pg_catalog.%I USING btree AS '
                               'OPERATOR 1 pg_catalog.<, OPERATOR 2 pg_catalog.<=, OPERATOR 3 pg_catalog.=, OPERATOR 4 pg_catalog.>=, '
                               'OPERATOR 5 pg_catalog.>, FUNCTION 1 pg_catalog.%I(pg_catalog.%I, pg_catalog.%I)',
                               type_name || '_ops', type_name, type_name || '_cmp', type_name, type_name);
            END IF;
            IF NOT EXISTS (SELECT FROM pg_opclass WHERE opcname = type_name || '_hash_ops' AND opcmethod = (SELECT oid FROM pg_am WHERE amname = 'hash')) THEN
                EXECUTE format('CREATE OPERATOR CLASS pg_catalog.%I DEFAULT FOR TYPE pg_catalog.%I USING hash AS '
                               'OPERATOR 1 pg_catalog.=, FUNCTION 1 pg_catalog.%I(pg_catalog.%I)',
                               type_name || '_hash_ops', type_name, type_name || '_hash', type_name);
            END IF;
        END LOOP;
        IF NOT EXISTS (SELECT FROM pg_operator WHERE oprname = '||' AND oprleft = 'pg_catalog.varbyte'::regtype
                                                 AND oprright = 'pg_catalog.varbyte'::regtype) THEN
            CREATE OPERATOR pg_catalog.|| (LEFTARG = pg_catalog.varbyte, RIGHTARG = pg_catalog.varbyte, FUNCTION = pg_catalog.varbyte_concat);
        END IF;
    END
    $operators$;

    -- MARK: Conversions

    -- JSON without spaces, its members in the order written: how Redshift prints SUPER.
    CREATE OR REPLACE FUNCTION pg_standin.json_compact(value json) RETURNS text
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        BEGIN
            RETURN CASE json_typeof(value)
                WHEN 'object' THEN '{' || coalesce((SELECT string_agg(to_json(e.key)::text || ':' || pg_standin.json_compact(e.value), ','
                                                                      ORDER BY e.ordinality)
                                                      FROM json_each(value) WITH ORDINALITY AS e), '') || '}'
                WHEN 'array' THEN '[' || coalesce((SELECT string_agg(pg_standin.json_compact(e.value), ',' ORDER BY e.ordinality)
                                                     FROM json_array_elements(value) WITH ORDINALITY AS e), '') || ']'
                ELSE value::text
            END;
        END
        $f$;

    -- A value as SUPER: a string becomes a SUPER string (https://docs.aws.amazon.com/redshift/latest/dg/r_SUPER_type.html:
    -- "a string is a scalar SUPER value"), a number or a boolean its JSON scalar.
    CREATE OR REPLACE FUNCTION pg_standin.super_from_text(text) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.super_in(pg_catalog.textout(to_json($1)::text)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_varchar(character varying) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_text($1::text) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_bpchar(character) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_text($1::text) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_json(json) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.super_in(pg_catalog.textout(pg_standin.json_compact($1))) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_integer(integer) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_bigint(bigint) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_smallint(smallint) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_numeric(numeric) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_real(real) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_double(double precision) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_from_boolean(boolean) RETURNS pg_catalog.super
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_from_json(to_json($1)) $f$;

    -- A SUPER value as JSON, NULL when its text isn't JSON (a literal written straight into a SUPER column).
    CREATE OR REPLACE FUNCTION pg_standin.super_json(pg_catalog.super) RETURNS json
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        BEGIN
            RETURN pg_catalog.textin(pg_catalog.super_out($1))::json;
        EXCEPTION WHEN invalid_text_representation THEN
            RETURN NULL;
        END
        $f$;

    -- SUPER to a scalar type: the value when it's of that kind, NULL otherwise (Redshift's dynamic typing,
    -- https://docs.aws.amazon.com/redshift/latest/dg/query-super.html).
    CREATE OR REPLACE FUNCTION pg_standin.super_to_text(pg_catalog.super) RETURNS text
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
            SELECT CASE json_typeof(j) WHEN 'string' THEN j #>> '{}' WHEN 'number' THEN j::text WHEN 'boolean' THEN j::text END
              FROM pg_standin.super_json($1) AS j
        $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_varchar(pg_catalog.super) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_text($1)::character varying $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_numeric(pg_catalog.super) RETURNS numeric
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT CASE WHEN json_typeof(j) = 'number' THEN (j::text)::numeric END FROM pg_standin.super_json($1) AS j $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_integer(pg_catalog.super) RETURNS integer
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_numeric($1)::integer $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_bigint(pg_catalog.super) RETURNS bigint
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_numeric($1)::bigint $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_smallint(pg_catalog.super) RETURNS smallint
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_numeric($1)::smallint $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_double(pg_catalog.super) RETURNS double precision
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_numeric($1)::double precision $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_real(pg_catalog.super) RETURNS real
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.super_to_numeric($1)::real $f$;
    CREATE OR REPLACE FUNCTION pg_standin.super_to_boolean(pg_catalog.super) RETURNS boolean
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$ SELECT CASE WHEN json_typeof(j) = 'boolean' THEN (j::text)::boolean END FROM pg_standin.super_json($1) AS j $f$;

    -- VARBYTE from a string: the string's UTF-8 bytes (https://docs.aws.amazon.com/redshift/latest/dg/r_VARBYTE_type.html).
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_from_text(text) RETURNS pg_catalog.varbyte
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_catalog.varbyte_in(pg_catalog.textout(encode(convert_to($1, 'UTF8'), 'hex'))) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_from_varchar(character varying) RETURNS pg_catalog.varbyte
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.varbyte_from_text($1::text) $f$;
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_from_bpchar(character) RETURNS pg_catalog.varbyte
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.varbyte_from_text($1::text) $f$;
    -- A VARBYTE's bytes, and the string they spell in UTF-8.
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_bytes(pg_catalog.varbyte) RETURNS bytea
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT decode(pg_catalog.textin(pg_catalog.varbyte_out($1)), 'hex') $f$;
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_to_text(pg_catalog.varbyte) RETURNS text
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT convert_from(pg_standin.varbyte_bytes($1), 'UTF8') $f$;
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_to_varchar(pg_catalog.varbyte) RETURNS character varying
        LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $f$ SELECT pg_standin.varbyte_to_text($1)::character varying $f$;
    -- VARBYTE(n) to VARBYTE(m): Redshift keeps lengths in bytes, two hex digits each.
    CREATE OR REPLACE FUNCTION pg_standin.varbyte_length_coerce(pg_catalog.varbyte, integer, boolean) RETURNS pg_catalog.varbyte
        LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
        AS $f$
        DECLARE
            digits text := pg_catalog.textin(pg_catalog.varbyte_out($1));
        BEGIN
            IF $2 < 4 OR length(digits) <= ($2 - 4) * 2 THEN
                RETURN $1;
            END IF;
            IF $3 THEN
                RETURN pg_catalog.varbyte_in(pg_catalog.textout(left(digits, ($2 - 4) * 2)));
            END IF;
            RAISE EXCEPTION 'value too long for type varbyte(%)', $2 - 4 USING ERRCODE = '22001';
        END
        $f$;

    DO $casts$
    DECLARE
        spec record;
    BEGIN
        FOR spec IN SELECT * FROM (VALUES
                ('text', 'super', 'pg_standin.super_from_text(text)', 'a'),
                ('character varying', 'super', 'pg_standin.super_from_varchar(character varying)', 'a'),
                ('character', 'super', 'pg_standin.super_from_bpchar(character)', 'a'),
                ('integer', 'super', 'pg_standin.super_from_integer(integer)', 'a'),
                ('bigint', 'super', 'pg_standin.super_from_bigint(bigint)', 'a'),
                ('smallint', 'super', 'pg_standin.super_from_smallint(smallint)', 'a'),
                ('numeric', 'super', 'pg_standin.super_from_numeric(numeric)', 'a'),
                ('real', 'super', 'pg_standin.super_from_real(real)', 'a'),
                ('double precision', 'super', 'pg_standin.super_from_double(double precision)', 'a'),
                ('boolean', 'super', 'pg_standin.super_from_boolean(boolean)', 'a'),
                ('super', 'text', 'pg_standin.super_to_text(pg_catalog.super)', 'a'),
                ('super', 'character varying', 'pg_standin.super_to_varchar(pg_catalog.super)', 'a'),
                ('super', 'numeric', 'pg_standin.super_to_numeric(pg_catalog.super)', 'a'),
                ('super', 'integer', 'pg_standin.super_to_integer(pg_catalog.super)', 'a'),
                ('super', 'bigint', 'pg_standin.super_to_bigint(pg_catalog.super)', 'a'),
                ('super', 'smallint', 'pg_standin.super_to_smallint(pg_catalog.super)', 'a'),
                ('super', 'double precision', 'pg_standin.super_to_double(pg_catalog.super)', 'a'),
                ('super', 'real', 'pg_standin.super_to_real(pg_catalog.super)', 'a'),
                ('super', 'boolean', 'pg_standin.super_to_boolean(pg_catalog.super)', 'a'),
                ('text', 'varbyte', 'pg_standin.varbyte_from_text(text)', 'a'),
                ('character varying', 'varbyte', 'pg_standin.varbyte_from_varchar(character varying)', 'a'),
                ('character', 'varbyte', 'pg_standin.varbyte_from_bpchar(character)', 'a'),
                ('varbyte', 'text', 'pg_standin.varbyte_to_text(pg_catalog.varbyte)', 'e'),
                ('varbyte', 'character varying', 'pg_standin.varbyte_to_varchar(pg_catalog.varbyte)', 'e'),
                ('varbyte', 'varbyte', 'pg_standin.varbyte_length_coerce(pg_catalog.varbyte, integer, boolean)', 'i'),
                ('hllsketch', 'text', NULL, 'a'),
                ('hllsketch', 'character varying', NULL, 'a'),
                ('text', 'hllsketch', NULL, 'a'),
                ('character varying', 'hllsketch', NULL, 'a'),
                ('geometry', 'text', NULL, 'e'),
                ('geography', 'text', NULL, 'e'),
                ('geometry', 'geography', NULL, 'e'),
                ('geography', 'geometry', NULL, 'e'),
                ('geometry', 'geometryhex', NULL, 'i'),
                ('geometryhex', 'geometry', NULL, 'i')) AS s(source, target, function_signature, context) LOOP
            CONTINUE WHEN EXISTS (SELECT FROM pg_cast
                                   WHERE castsource = (CASE WHEN spec.source IN ('super', 'varbyte', 'hllsketch', 'geometry', 'geography', 'geometryhex')
                                                            THEN 'pg_catalog.' || spec.source ELSE spec.source END)::regtype
                                     AND casttarget = (CASE WHEN spec.target IN ('super', 'varbyte', 'hllsketch', 'geometry', 'geography', 'geometryhex')
                                                            THEN 'pg_catalog.' || spec.target ELSE spec.target END)::regtype);
            EXECUTE format('CREATE CAST (%s AS %s) %s %s',
                           CASE WHEN spec.source IN ('super', 'varbyte', 'hllsketch', 'geometry', 'geography', 'geometryhex') THEN 'pg_catalog.' || spec.source ELSE spec.source END,
                           CASE WHEN spec.target IN ('super', 'varbyte', 'hllsketch', 'geometry', 'geography', 'geometryhex') THEN 'pg_catalog.' || spec.target ELSE spec.target END,
                           CASE WHEN spec.function_signature IS NULL THEN 'WITHOUT FUNCTION' ELSE 'WITH FUNCTION ' || spec.function_signature END,
                           CASE spec.context WHEN 'a' THEN 'AS ASSIGNMENT' WHEN 'i' THEN 'AS IMPLICIT' ELSE '' END);
        END LOOP;
    END
    $casts$;

    -- MARK: Collation

    -- COLLATE CASE_INSENSITIVE (https://docs.aws.amazon.com/redshift/latest/dg/r_collation.html); the rewriter drops
    -- CASE_SENSITIVE, the default.
    DO $collations$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_collation WHERE collname = 'case_insensitive' AND collnamespace = 'pg_catalog'::regnamespace) THEN
            BEGIN
                CREATE COLLATION pg_catalog.case_insensitive (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
            EXCEPTION WHEN OTHERS THEN
                -- A server without ICU: the name still resolves, comparing as the default does.
                CREATE COLLATION pg_catalog.case_insensitive FROM "C";
            END;
        END IF;
    END
    $collations$;
    """#)
}
