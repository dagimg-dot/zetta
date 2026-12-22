//! Catalog queries and type names for Postgres. Beside each query is the row it returns, whose
//! fields `row.read` matches to the columns by name.

pub const CatalogTable = struct {
    schema: []const u8,
    /// Null, as is `kind`, for the one row of an empty schema.
    name: ?[]const u8,
    /// `pg_class.relkind`.
    kind: ?u8,
    approx_rows: ?u64,
};

pub const catalog =
    \\select n.nspname as schema, c.relname as name, c.relkind::text as kind,
    \\       case when c.relkind in ('r', 'p', 'm') and c.reltuples >= 0 then c.reltuples::bigint end as approx_rows
    \\from pg_namespace n
    \\left join pg_class c on c.relnamespace = n.oid and c.relkind in ('r', 'p', 'v', 'm', 'f')
    \\where n.nspname <> 'information_schema' and n.nspname not like 'pg\_%'
    \\order by n.nspname, c.relname
;

pub const Column = struct {
    name: []const u8,
    type_name: []const u8,
    nullable: bool,
    primary_key: bool,
    /// For a generated column, its expression.
    default_value: ?[]const u8,
    comment: ?[]const u8,
    quoted_name: []const u8,
    /// `attidentity`: 'a' for always, 'd' for by default.
    identity: ?u8,
    /// `attgenerated`: 's' for stored, 'v' for virtual.
    generated: ?u8,
    /// Seen through a domain over an enum. Null for any other type.
    enum_labels: ?[]const []const u8,
};

pub const columns =
    \\select a.attname as name,
    \\       format_type(a.atttypid, a.atttypmod) as type_name,
    \\       not a.attnotnull as nullable,
    \\       coalesce(i.indisprimary, false) as primary_key,
    \\       pg_get_expr(d.adbin, d.adrelid) as default_value,
    \\       col_description(c.oid, a.attnum) as comment,
    \\       quote_ident(a.attname) as quoted_name,
    \\       a.attidentity::text as identity,
    \\       a.attgenerated::text as generated,
    \\       (select json_agg(e.enumlabel order by e.enumsortorder) from pg_enum e
    \\        where e.enumtypid = coalesce(nullif(t.typbasetype, 0), t.oid))::text as enum_labels
    \\from pg_attribute a
    \\join pg_type t on t.oid = a.atttypid
    \\join pg_class c on c.oid = a.attrelid
    \\join pg_namespace n on n.oid = c.relnamespace
    \\left join pg_index i on i.indrelid = c.oid and i.indisprimary and a.attnum = any(i.indkey)
    \\left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
    \\where n.nspname = $1 and c.relname = $2 and a.attnum > 0 and not a.attisdropped
    \\order by a.attnum
;

pub const relation_exists =
    \\select 1 from pg_class c
    \\join pg_namespace n on n.oid = c.relnamespace
    \\where n.nspname = $1 and c.relname = $2 and c.relkind in ('r', 'p', 'v', 'm', 'f')
;

pub const DetailTable = struct {
    schema: []const u8,
    name: []const u8,
    /// `pg_class.relkind`.
    kind: u8,
    approx_rows: ?u64,
    /// The sizes are null for a view and a foreign table, which store nothing here.
    total_bytes: ?u64,
    table_bytes: ?u64,
    index_bytes: ?u64,
    comment: ?[]const u8,
    view_definition: ?[]const u8,
    /// `schema.name`, quoted where Postgres needs it.
    qualified_name: []const u8,
    partition_key: ?[]const u8,
};

/// Every detail query takes the schema as $1 and the table as $2.
pub const detail_table =
    \\select n.nspname as schema, c.relname as name, c.relkind::text as kind,
    \\       case when c.relkind in ('r', 'p', 'm') and c.reltuples >= 0 then c.reltuples::bigint end as approx_rows,
    \\       case when c.relkind in ('r', 'p', 'm') then pg_total_relation_size(c.oid) end as total_bytes,
    \\       case when c.relkind in ('r', 'p', 'm') then pg_relation_size(c.oid) end as table_bytes,
    \\       case when c.relkind in ('r', 'p', 'm') then pg_indexes_size(c.oid) end as index_bytes,
    \\       obj_description(c.oid, 'pg_class') as comment,
    \\       case when c.relkind in ('v', 'm') then pg_get_viewdef(c.oid, true) end as view_definition,
    \\       format('%I.%I', n.nspname, c.relname) as qualified_name,
    \\       case when c.relkind = 'p' then pg_get_partkeydef(c.oid) end as partition_key
    \\from pg_class c
    \\join pg_namespace n on n.oid = c.relnamespace
    \\where n.nspname = $1 and c.relname = $2 and c.relkind in ('r', 'p', 'v', 'm', 'f')
;

/// A JSON array of the names of attribute numbers `keys` on relation `rel`, in key order.
fn attnames(comptime keys: []const u8, comptime rel: []const u8) []const u8 {
    return "coalesce((select json_agg(a.attname order by k.ord) from unnest(" ++ keys ++
        ") with ordinality k(attnum, ord) join pg_attribute a on a.attrelid = " ++ rel ++
        " and a.attnum = k.attnum), '[]')::text";
}

pub const Constraint = struct {
    name: []const u8,
    /// `pg_constraint.contype`.
    kind: u8,
    definition: []const u8,
    columns: []const []const u8,
    quoted_name: []const u8,
};

pub const detail_constraints =
    \\select con.conname as name, con.contype::text as kind, pg_get_constraintdef(con.oid, true) as definition,
++ "       " ++ attnames("con.conkey", "con.conrelid") ++ " as columns,\n" ++
    \\       quote_ident(con.conname) as quoted_name
    \\from pg_constraint con
    \\join pg_class c on c.oid = con.conrelid
    \\join pg_namespace n on n.oid = c.relnamespace
    \\where n.nspname = $1 and c.relname = $2 and con.contype in ('p', 'u', 'f', 'c', 'x')
    \\order by case con.contype when 'p' then 0 when 'u' then 1 when 'f' then 2 when 'c' then 3 else 4 end, con.conname
;

/// A foreign key, seen from either end.
pub const Reference = struct {
    name: []const u8,
    /// The table at the other end.
    schema: []const u8,
    table_name: []const u8,
    columns: []const []const u8,
    ref_columns: []const []const u8,
    /// `confupdtype` and `confdeltype`.
    on_update: u8,
    on_delete: u8,
};

/// The end of a `Reference` query's select list, after the table at the other end.
const reference_columns = "       " ++ attnames("con.conkey", "con.conrelid") ++ " as columns,\n" ++
    "       " ++ attnames("con.confkey", "con.confrelid") ++ " as ref_columns,\n" ++
    "       con.confupdtype::text as on_update, con.confdeltype::text as on_delete\n";

pub const detail_foreign_keys =
    \\select con.conname as name, rn.nspname as schema, rc.relname as table_name,
++ "\n" ++ reference_columns ++
    \\from pg_constraint con
    \\join pg_class c on c.oid = con.conrelid
    \\join pg_namespace n on n.oid = c.relnamespace
    \\join pg_class rc on rc.oid = con.confrelid
    \\join pg_namespace rn on rn.oid = rc.relnamespace
    \\where con.contype = 'f' and n.nspname = $1 and c.relname = $2
    \\order by con.conname
;

/// Constraints copied onto partitions (conparentid <> 0) would list one reference many times.
pub const detail_referenced_by =
    \\select con.conname as name, cn.nspname as schema, cc.relname as table_name,
++ "\n" ++ reference_columns ++
    \\from pg_constraint con
    \\join pg_class t on t.oid = con.confrelid
    \\join pg_namespace tn on tn.oid = t.relnamespace
    \\join pg_class cc on cc.oid = con.conrelid
    \\join pg_namespace cn on cn.oid = cc.relnamespace
    \\where con.contype = 'f' and con.conparentid = 0 and tn.nspname = $1 and t.relname = $2
    \\order by cn.nspname, cc.relname, con.conname
;

pub const Index = struct {
    name: []const u8,
    is_unique: bool,
    is_primary: bool,
    method: []const u8,
    predicate: ?[]const u8,
    definition: []const u8,
    size_bytes: ?u64,
    /// Null for a system table's index, which these statistics leave out.
    scans: ?u64,
    columns: []const []const u8,
    owned_by_constraint: bool,
};

pub const detail_indexes =
    \\select ic.relname as name, i.indisunique as is_unique, i.indisprimary as is_primary, am.amname as method,
    \\       pg_get_expr(i.indpred, i.indrelid, true) as predicate,
    \\       pg_get_indexdef(i.indexrelid) as definition,
    \\       pg_relation_size(i.indexrelid) as size_bytes,
    \\       s.idx_scan as scans,
    \\       (select json_agg(pg_get_indexdef(i.indexrelid, k, true) order by k)
    \\          from generate_series(1, i.indnkeyatts::int) k)::text as columns,
    \\       exists (select 1 from pg_constraint con where con.conindid = i.indexrelid
    \\               and con.conrelid = i.indrelid and con.contype in ('p', 'u', 'x')) as owned_by_constraint
    \\from pg_index i
    \\join pg_class c on c.oid = i.indrelid
    \\join pg_namespace n on n.oid = c.relnamespace
    \\join pg_class ic on ic.oid = i.indexrelid
    \\join pg_am am on am.oid = ic.relam
    \\left join pg_stat_user_indexes s on s.indexrelid = i.indexrelid
    \\where n.nspname = $1 and c.relname = $2
    \\order by i.indisprimary desc, ic.relname
;

pub const Trigger = struct {
    name: []const u8,
    /// `pg_trigger.tgtype`, a set of bits.
    type_bits: u16,
    function: []const u8,
    definition: []const u8,
    enabled: bool,
};

pub const detail_triggers =
    \\select t.tgname as name, t.tgtype::int as type_bits, t.tgfoid::regproc::text as function,
    \\       pg_get_triggerdef(t.oid, true) as definition, t.tgenabled <> 'D' as enabled
    \\from pg_trigger t
    \\join pg_class c on c.oid = t.tgrelid
    \\join pg_namespace n on n.oid = c.relnamespace
    \\where n.nspname = $1 and c.relname = $2 and not t.tgisinternal
    \\order by t.tgname
;

pub const CatalogFunction = struct {
    schema: []const u8,
    name: []const u8,
    /// `pg_proc.prokind`.
    kind: u8,
    arguments: []const u8,
    returns: ?[]const u8,
};

/// Members of an extension are left out: a database with PostGIS would otherwise list thousands.
pub const catalog_functions =
    \\select n.nspname as schema, p.proname as name, p.prokind::text as kind,
    \\       pg_get_function_identity_arguments(p.oid) as arguments,
    \\       case when p.prokind <> 'p' then pg_get_function_result(p.oid) end as returns
    \\from pg_proc p
    \\join pg_namespace n on n.oid = p.pronamespace
    \\where n.nspname <> 'information_schema' and n.nspname not like 'pg\_%'
    \\  and not exists (select 1 from pg_depend d
    \\                  where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
    \\order by n.nspname, p.proname, arguments
;

pub const CallableFunction = struct {
    name: []const u8,
    /// `pg_proc.prokind`.
    kind: u8,
    arguments: []const u8,
    returns: ?[]const u8,
};

/// What the search path lets an expression call. pg_catalog also holds the machinery behind types,
/// operators, indexes and aggregates, told apart by its pseudo-types and catalogued descriptions.
/// coalesce and its like are grammar, so no pg_proc row exists for them.
pub const callable_functions =
    \\select name, kind, arguments, returns from (
    \\  select p.proname as name, p.prokind::text as kind,
    \\         pg_get_function_identity_arguments(p.oid) as arguments,
    \\         pg_get_function_result(p.oid) as returns, p.pronargs::int as nargs
    \\  from pg_proc p
    \\  left join pg_description d
    \\    on d.objoid = p.oid and d.classoid = 'pg_proc'::regclass and d.objsubid = 0
    \\  where p.prokind <> 'p' and pg_function_is_visible(p.oid)
    \\    and p.prorettype not in ('internal'::regtype, 'cstring'::regtype, 'trigger'::regtype,
    \\                             'event_trigger'::regtype, 'language_handler'::regtype,
    \\                             'fdw_handler'::regtype, 'index_am_handler'::regtype,
    \\                             'tsm_handler'::regtype, 'table_am_handler'::regtype)
    \\    and not p.proargtypes::oid[] && array['internal'::regtype::oid, 'cstring'::regtype::oid]
    \\    and (p.pronamespace <> 'pg_catalog'::regnamespace or coalesce(d.description, '') !~
    \\         '^(implementation of|I/O|hash|less-equal-greater|statistics:|smaller of|larger of|aggregate [a-z]+ function|for use by pg_|sort support|planner support|map )')
    \\  union all
    \\  select * from (values
    \\    ('coalesce', 'f', 'value, ...', 'first non-null argument', 1),
    \\    ('greatest', 'f', 'value, ...', 'largest argument', 1),
    \\    ('least', 'f', 'value, ...', 'smallest argument', 1),
    \\    ('nullif', 'f', 'a, b', 'null when equal, else a', 2)
    \\  ) as grammar
    \\) f
    \\order by name collate "C", nargs, arguments
;

pub const FunctionDetail = struct {
    schema: []const u8,
    name: []const u8,
    /// `pg_proc.prokind`.
    kind: u8,
    arguments: []const u8,
    signature: []const u8,
    returns: ?[]const u8,
    language: []const u8,
    /// `pg_proc.provolatile`.
    volatility: u8,
    strict: bool,
    security_definer: bool,
    owner: []const u8,
    comment: ?[]const u8,
    definition: ?[]const u8,
    call: ?[]const u8,
};

/// $1 is the schema, $2 the name and $3 the identity arguments, which together pick one overload.
pub const function_detail =
    \\with f as (
    \\  select p.*, n.nspname,
    \\         pg_get_function_identity_arguments(p.oid) as identity,
    \\         format('%I.%I', n.nspname, p.proname) as quoted
    \\  from pg_proc p
    \\  join pg_namespace n on n.oid = p.pronamespace
    \\  where n.nspname = $1 and p.proname = $2
    \\), a as (
    \\  select f.*, case when f.identity = '' then '' else '/* ' || f.identity || ' */' end as hole
    \\  from f where f.identity = $3
    \\)
    \\select a.nspname as schema, a.proname as name, a.prokind::text as kind, a.identity as arguments,
    \\       pg_get_function_arguments(a.oid) as signature,
    \\       case when a.prokind <> 'p' then pg_get_function_result(a.oid) end as returns,
    \\       l.lanname as language, a.provolatile::text as volatility, a.proisstrict as strict,
    \\       a.prosecdef as security_definer,
    \\       pg_get_userbyid(a.proowner) as owner,
    \\       obj_description(a.oid, 'pg_proc') as comment,
    \\       case when a.prokind <> 'a' then pg_get_functiondef(a.oid) end as definition,
    \\       case
    \\         when a.prorettype in ('trigger'::regtype, 'event_trigger'::regtype) then null
    \\         when a.prokind = 'p' then format('call %s(%s);', a.quoted, a.hole)
    \\         when a.prokind = 'a' then format('select %s(%s);', a.quoted, a.hole)
    \\         when a.prokind = 'w' then format('select %s(%s) over ();', a.quoted, a.hole)
    \\         else format('select * from %s(%s);', a.quoted, a.hole)
    \\       end as call
    \\from a
    \\join pg_language l on l.oid = a.prolang
;

pub const type_name_lookup = "select format_type($1::oid, null)";

/// Short names for the built-in types, so most result sets need no lookup.
pub fn builtinTypeName(oid: c_uint) ?[]const u8 {
    return switch (oid) {
        16 => "boolean",
        17 => "bytea",
        18 => "char",
        19 => "name",
        20 => "bigint",
        21 => "smallint",
        23 => "integer",
        25 => "text",
        26 => "oid",
        114 => "json",
        142 => "xml",
        650 => "cidr",
        700 => "real",
        701 => "double precision",
        790 => "money",
        829 => "macaddr",
        869 => "inet",
        1000 => "boolean[]",
        1005 => "smallint[]",
        1007 => "integer[]",
        1009 => "text[]",
        1015 => "varchar[]",
        1016 => "bigint[]",
        1021 => "real[]",
        1022 => "double precision[]",
        1042 => "char",
        1043 => "varchar",
        1082 => "date",
        1083 => "time",
        1114 => "timestamp",
        1184 => "timestamptz",
        1186 => "interval",
        1266 => "timetz",
        1560 => "bit",
        1562 => "varbit",
        1700 => "numeric",
        2950 => "uuid",
        2951 => "uuid[]",
        3614 => "tsvector",
        3802 => "jsonb",
        3807 => "jsonb[]",
        else => null,
    };
}
