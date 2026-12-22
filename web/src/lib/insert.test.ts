import { expect, test } from "bun:test";
import {
	changed,
	fixedList,
	initialMode,
	insertSql,
	literal,
	prefill,
	quoteLiteral,
	rowKey,
	updateSql,
} from "./insert";

const t = { schema: "public", table: "users" };

const col = { type: "text", default: null, nullable: false, primaryKey: false, generated: false };

test("a column starts on its default, then null, then a value it must be given", () => {
	expect(initialMode({ ...col, default: "nextval('s')", primaryKey: true }, true)).toBe("default");
	expect(initialMode({ ...col, nullable: true }, false)).toBe("null");
	expect(initialMode(col, false)).toBe("value");
	expect(initialMode({ ...col, nullable: true, primaryKey: true }, true)).toBe("value");
});

test("a generated column only ever takes its default", () => {
	expect(initialMode({ ...col, generated: true }, false)).toBe("default");
	expect(initialMode({ ...col, nullable: true, generated: true }, false)).toBe("default");
});

test("a lone integer key numbers itself, a key in a composite does not", () => {
	const key = { ...col, type: "INTEGER", primaryKey: true };
	expect(initialMode(key, true)).toBe("default");
	expect(initialMode({ ...key, type: "bigint" }, true)).toBe("default");
	expect(initialMode(key, false)).toBe("value");
});

test("quotes inside a value are doubled", () => {
	expect(quoteLiteral("it's", "postgres")).toBe("'it''s'");
	expect(quoteLiteral("it's", "sqlite")).toBe("'it''s'");
});

test("a backslash takes the escape form on Postgres only", () => {
	expect(quoteLiteral("a\\b'c", "postgres")).toBe("E'a\\\\b''c'");
	expect(quoteLiteral("a\\b", "sqlite")).toBe("'a\\b'");
});

test("columns left to their default are not named", () => {
	const sql = insertSql(
		t,
		[
			{ name: "id", field: { mode: "default", value: "" } },
			{ name: "name", field: { mode: "value", value: "Ada" } },
			{ name: "Note", field: { mode: "null", value: "ignored" } },
		],
		"postgres",
	);
	expect(sql).toBe(`insert into "public"."users" ("name", "Note")\nvalues ('Ada', null)`);
});

test("an empty value is an empty string, not null", () => {
	expect(insertSql(t, [{ name: "a", field: { mode: "value", value: "" } }], "sqlite")).toBe(
		`insert into "public"."users" ("a")\nvalues ('')`,
	);
});

test("a row of defaults takes default values", () => {
	expect(insertSql(t, [{ name: "id", field: { mode: "default", value: "" } }], "sqlite")).toBe(
		`insert into "public"."users" default values`,
	);
	expect(insertSql(t, [], "postgres", true)).toBe(
		`insert into "public"."users" default values\nreturning *`,
	);
});

test("names that need quoting cannot break out", () => {
	const sql = insertSql(
		{ schema: 'we"ird', table: "t" },
		[{ name: 'a"b', field: { mode: "value", value: "1" } }],
		"postgres",
		true,
	);
	expect(sql).toBe(`insert into "we""ird"."t" ("a""b")\nvalues ('1')\nreturning *`);
});

const users = [
	{ name: "id", type: "integer", default: null, nullable: false, primaryKey: true },
	{ name: "name", type: "text", default: null, nullable: false, primaryKey: false },
	{ name: "note", type: "text", default: null, nullable: true, primaryKey: false },
	{ name: "made", type: "timestamptz", default: "now()", nullable: false, primaryKey: false },
].map((c) => ({ ...c, generated: false }));

test("a copy keeps every value but lets a self-numbering key pick a new one", () => {
	const row = { id: "7", name: "Ada", note: null, made: "2026-01-01 00:00:00+00" };
	expect(prefill(users, row, "copy")).toEqual({
		id: { mode: "default", value: "" },
		name: { mode: "value", value: "Ada" },
		note: { mode: "null", value: "" },
		made: { mode: "value", value: "2026-01-01 00:00:00+00" },
	});
});

test("an edit keeps the key, and a copy keeps a key that does not number itself", () => {
	const row = { id: "7", name: "Ada", note: "", made: "x" };
	expect(prefill(users, row, "edit").id).toEqual({ mode: "value", value: "7" });
	const pair = users.map((c) => (c.name === "name" ? { ...c, primaryKey: true } : c));
	expect(prefill(pair, row, "copy").id).toEqual({ mode: "value", value: "7" });
});

test("prefilled text stays exact: empty, spaces, line breaks and long values", () => {
	const long = "x".repeat(200_000);
	const row = { id: "1", name: "  two\nlines \t", note: "", made: long };
	const f = prefill(users, row, "edit");
	expect(f.name).toEqual({ mode: "value", value: "  two\nlines \t" });
	expect(f.note).toEqual({ mode: "value", value: "" });
	expect(f.made?.value).toBe(long);
});

test("a copy leaves a generated column to the database, an edit shows its value", () => {
	const calc = [
		...users,
		{ ...col, name: "twice", type: "integer", default: "(n * 2)", generated: true },
	];
	const row = { id: "7", name: "Ada", note: null, made: "x", twice: "14" };
	expect(prefill(calc, row, "copy").twice).toEqual({ mode: "default", value: "" });
	expect(prefill(calc, row, "edit").twice).toEqual({ mode: "value", value: "14" });
	const sql = insertSql(
		t,
		calc.map((c) => ({
			name: c.name,
			field: prefill(calc, row, "copy")[c.name] ?? { mode: "value", value: "" },
		})),
		"postgres",
	);
	expect(sql).not.toContain("twice");
});

test("a column the row lacks starts as it would in an empty form", () => {
	expect(prefill(users, { id: "1" }, "edit").note).toEqual({ mode: "null", value: "" });
});

test("a field is changed once it differs from the row, null and empty text apart", () => {
	expect(changed({ mode: "value", value: "a" }, "a")).toBe(false);
	expect(changed({ mode: "value", value: "b" }, "a")).toBe(true);
	expect(changed({ mode: "null", value: "a" }, "a")).toBe(true);
	expect(changed({ mode: "null", value: "" }, null)).toBe(false);
	expect(changed({ mode: "value", value: "" }, null)).toBe(true);
	expect(changed({ mode: "value", value: "" }, "")).toBe(false);
	expect(changed({ mode: "value", value: "a" }, undefined)).toBe(false);
});

test("a row has a key only when the table has one and the row holds all of it", () => {
	expect(rowKey(users, { id: "7", name: "Ada" })).toEqual([
		{ name: "id", type: "integer", value: "7" },
	]);
	expect(rowKey(users, { name: "Ada" })).toBeNull();
	expect(
		rowKey(
			users.map((c) => ({ ...c, primaryKey: false })),
			{ id: "7" },
		),
	).toBeNull();
});

test("an update sets only what changed and finds the row by its key", () => {
	const sql = updateSql(
		t,
		[
			{ name: "id", field: { mode: "value", value: "7" }, original: "7" },
			{ name: "name", field: { mode: "value", value: "Ada L." }, original: "Ada" },
			{ name: "note", field: { mode: "null", value: "" }, original: "hi" },
			{ name: "made", field: { mode: "value", value: "same" }, original: "same" },
		],
		[{ name: "id", value: "7" }],
		"postgres",
		true,
	);
	expect(sql).toBe(
		`update "public"."users"\nset "name" = 'Ada L.',\n    "note" = null\nwhere "id" = '7'\nreturning *`,
	);
});

test("an update with nothing changed is no statement", () => {
	const cols = [{ name: "a", field: { mode: "value" as const, value: "1" }, original: "1" }];
	expect(updateSql(t, cols, [{ name: "a", value: "1" }], "sqlite")).toBeNull();
});

test("a composite key matches every part, a null part with is null", () => {
	const sql = updateSql(
		t,
		[{ name: "v", field: { mode: "value", value: "it's" }, original: "x" }],
		[
			{ name: "a", value: "1" },
			{ name: 'b"', value: null },
		],
		"sqlite",
	);
	expect(sql).toBe(`update "public"."users"\nset "v" = 'it''s'\nwhere "a" = '1' and "b""" is null`);
});

test("a blob goes back as a blob literal on SQLite and as bytea text on Postgres", () => {
	expect(literal("\\x00ff", "sqlite", "BLOB")).toBe("X'00ff'");
	expect(literal("\\x00ff", "sqlite", "TEXT")).toBe("'\\x00ff'");
	expect(literal("\\x00ff", "sqlite")).toBe("'\\x00ff'");
	expect(literal("\\x00ff", "postgres", "bytea")).toBe("E'\\\\x00ff'");
	expect(
		insertSql(t, [{ name: "b", type: "blob", field: { mode: "value", value: "\\xab" } }], "sqlite"),
	).toBe(`insert into "public"."users" ("b")\nvalues (X'ab')`);
});

test("a fixed list also offers the value a row holds, and the one it was opened with", () => {
	const list = ["new", "done"];
	const value = (v: string) => ({ mode: "value" as const, value: v });
	expect(fixedList("text", list, value("done"))).toEqual({ options: list, value: "done" });
	expect(fixedList("text", list, value("Done")).options).toEqual(["new", "done", "Done"]);
	expect(fixedList("text", list, value("new"), "Old")).toEqual({
		options: ["new", "done", "Old"],
		value: "new",
	});
	expect(fixedList("text", list, value(""))).toEqual({ options: list, value: null });
	expect(fixedList("text", list, { mode: "null", value: "old" })).toEqual({
		options: list,
		value: null,
	});
});

test("a padded character column matches its list", () => {
	const field = { mode: "value" as const, value: "a    " };
	expect(fixedList("character(5)", ["a", "b"], field, "a    ")).toEqual({
		options: ["a", "b"],
		value: "a",
	});
	expect(fixedList("character varying(5)", ["a"], field).options).toEqual(["a", "a    "]);
});

test("a listed number goes into an untyped SQLite column as a number", () => {
	const flag = { name: "f", type: "", allowedValues: ["0", "1"] };
	const sql = (c: object, value: string, d: "sqlite" | "postgres" = "sqlite") =>
		insertSql({ schema: "m", table: "t" }, [{ ...flag, ...c, field: { mode: "value", value } }], d);
	expect(sql({}, "1")).toContain("values (1)");
	expect(sql({}, "7")).toContain("values ('7')");
	expect(sql({ type: "integer" }, "1")).toContain("values ('1')");
	expect(sql({ allowedValues: null }, "1")).toContain("values ('1')");
	expect(sql({}, "1", "postgres")).toContain("values ('1')");
});
