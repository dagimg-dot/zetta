import type { Adapter, Column } from "./api";
import { quoteIdent } from "./query";
import { isBlob } from "./value";

/** What a column gets in a new row: the text typed for it, NULL, or the column's default. */
export type FieldMode = "value" | "null" | "default";

export interface Field {
	mode: FieldMode;
	value: string;
}

/**
 * The mode a column starts in: its default when it has one, NULL when it may be empty, and a value
 * otherwise, so an untouched form asks only for what the table cannot fill in itself. A lone
 * integer key with no default is an identity column or SQLite's rowid, which number themselves.
 * A generated column takes nothing but its default.
 */
export function initialMode(
	c: Pick<Column, "type" | "default" | "nullable" | "primaryKey" | "generated">,
	soleKey: boolean,
): FieldMode {
	if (c.generated || c.default !== null) return "default";
	if (soleKey && c.primaryKey && /int/i.test(c.type)) return "default";
	if (c.nullable && !c.primaryKey) return "null";
	return "value";
}

/**
 * Text as a string literal the database coerces to the column's type. Postgres reads backslashes
 * literally only while `standard_conforming_strings` is on, so text with one uses the escape form,
 * which reads them the same way whatever that setting is.
 */
export function quoteLiteral(text: string, dialect: Adapter): string {
	const quoted = text.replaceAll("'", "''");
	if (dialect === "postgres" && text.includes("\\")) return `E'${quoted.replaceAll("\\", "\\\\")}'`;
	return `'${quoted}'`;
}

/**
 * A field's text as SQL. SQLite stores a string as text even in a BLOB column, so a blob, which
 * arrives as `\x` and hex, goes back as a blob literal there. Postgres reads `\x` hex as bytea.
 */
export function literal(text: string, dialect: Adapter, type = ""): string {
	if (dialect === "sqlite" && type && isBlob(text, type)) return `X'${text.slice(2)}'`;
	return quoteLiteral(text, dialect);
}

/**
 * The dropdown of a column with a fixed list. It also offers the value the row was opened with and
 * the field's own when the list lacks them, since a row can hold one from before the rule or one
 * that differs only by case. Postgres pads `character(n)` with spaces that mean nothing.
 */
export function fixedList(
	type: string,
	allowed: readonly string[],
	field: Field,
	original?: string | null,
): { options: string[]; value: string | null } {
	const plain = (v: string) => (/^character\(/.test(type) ? v.trimEnd() : v);
	const current = field.mode === "value" ? plain(field.value) : null;
	const extra = [original ? plain(original) : null, current].filter((v): v is string => !!v);
	const options = [...new Set([...allowed.map(plain), ...extra])];
	return { options, value: current !== null && options.includes(current) ? current : null };
}

/** A row's values by column name, as the grid holds them. */
export type RowValues = Readonly<Record<string, string | null>>;

/**
 * Fields filled from a row. A copy leaves a key that numbers itself and a generated column to their
 * defaults, so the database fills them in afresh; every other column takes the row's value as it
 * is, NULL included. An edit shows a generated column's value, which the form keeps unchanged.
 */
export function prefill(
	columns: readonly Pick<
		Column,
		"name" | "type" | "default" | "nullable" | "primaryKey" | "generated"
	>[],
	row: RowValues,
	purpose: "copy" | "edit",
): Record<string, Field> {
	const soleKey = columns.filter((c) => c.primaryKey).length === 1;
	return Object.fromEntries(
		columns.map((c): [string, Field] => {
			const v = row[c.name];
			if (v === undefined) return [c.name, { mode: initialMode(c, soleKey), value: "" }];
			if (
				purpose === "copy" &&
				(c.generated || (c.primaryKey && initialMode(c, soleKey) === "default"))
			)
				return [c.name, { mode: "default", value: "" }];
			return [c.name, v === null ? { mode: "null", value: "" } : { mode: "value", value: v }];
		}),
	);
}

/** Whether a field no longer says what the row held. A column the row did not have never counts. */
export function changed(field: Field, original: string | null | undefined): boolean {
	if (original === undefined) return false;
	if (original === null) return field.mode !== "null";
	return field.mode !== "value" || field.value !== original;
}

/** The primary key of a row by column, or null when the table has none or the row lacks a key column. */
export function rowKey(
	columns: readonly Pick<Column, "name" | "type" | "primaryKey">[],
	row: RowValues,
): { name: string; type: string; value: string | null }[] | null {
	const key = columns.filter((c) => c.primaryKey);
	if (!key.length || key.some((c) => row[c.name] === undefined)) return null;
	return key.map((c) => ({ name: c.name, type: c.type, value: row[c.name] ?? null }));
}

/**
 * One UPDATE for the row with this key, setting only the columns that changed, so a value the
 * browser could not hold exactly is never written back. Null when nothing changed.
 */
export function updateSql(
	target: { schema: string; table: string },
	columns: readonly {
		name: string;
		type?: string;
		allowedValues?: readonly string[] | null;
		field: Field;
		original: string | null | undefined;
	}[],
	key: readonly { name: string; type?: string; value: string | null }[],
	dialect: Adapter,
	returning = false,
): string | null {
	const sets = columns
		.filter((c) => changed(c.field, c.original))
		.map((c) => `${quoteIdent(c.name)} = ${valueSql(c, dialect)}`);
	if (!sets.length || !key.length) return null;
	const where = key
		.map((k) =>
			k.value === null
				? `${quoteIdent(k.name)} is null`
				: `${quoteIdent(k.name)} = ${literal(k.value, dialect, k.type)}`,
		)
		.join(" and ");
	const tail = returning ? "\nreturning *" : "";
	return `update ${quoteIdent(target.schema)}.${quoteIdent(target.table)}\nset ${sets.join(",\n    ")}\nwhere ${where}${tail}`;
}

function valueSql(
	c: { type?: string; allowedValues?: readonly string[] | null; field: Field },
	dialect: Adapter,
): string {
	const { mode, value } = c.field;
	if (mode === "null") return "null";
	if (mode === "default") return "default";
	// SQLite converts nothing for a column with no type, and its list holds numbers only as numbers.
	if (dialect === "sqlite" && c.type === "" && c.allowedValues?.includes(value))
		if (/^-?\d+$/.test(value)) return value;
	return literal(value, dialect, c.type);
}

/**
 * One INSERT for a row. Columns left to their default are not named, and a row with none named
 * takes DEFAULT VALUES. With `returning` the database sends the row back as stored.
 */
export function insertSql(
	target: { schema: string; table: string },
	columns: readonly {
		name: string;
		type?: string;
		allowedValues?: readonly string[] | null;
		field: Field;
	}[],
	dialect: Adapter,
	returning = false,
): string {
	const named = columns.filter((c) => c.field.mode !== "default");
	const into = `insert into ${quoteIdent(target.schema)}.${quoteIdent(target.table)}`;
	const tail = returning ? "\nreturning *" : "";
	if (!named.length) return `${into} default values${tail}`;
	const names = named.map((c) => quoteIdent(c.name)).join(", ");
	const values = named.map((c) => valueSql(c, dialect)).join(", ");
	return `${into} (${names})\nvalues (${values})${tail}`;
}
