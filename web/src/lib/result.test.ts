import { expect, test } from "bun:test";
import type { ResultSet } from "./api";
import { findRow, sameResult, sameRowsAt, smallResult } from "./result";

const result = (rows: (string | null)[][], elapsedMs = 1): ResultSet => ({
	columns: [{ name: "a", type: "text" }],
	rows,
	rowCount: rows.length,
	rowCountExact: true,
	truncated: false,
	truncatedBy: "rows",
	command: "SELECT",
	elapsedMs,
});

test("the same rows answered at another speed are the same result", () => {
	expect(sameResult(result([["x"], [null]], 1), result([["x"], [null]], 900))).toBe(true);
});

test("one changed cell, even to null, is a different result", () => {
	expect(sameResult(result([["x"]]), result([["y"]]))).toBe(false);
	expect(sameResult(result([["x"]]), result([[null]]))).toBe(false);
});

test("a renamed column is a different result", () => {
	const renamed = { ...result([["x"]]), columns: [{ name: "b", type: "text" }] };
	expect(sameResult(result([["x"]]), renamed)).toBe(false);
});

test("a selection holds only while its rows stay where they were", () => {
	const before = result([["a"], ["b"], ["c"]]);
	expect(sameRowsAt(before, result([["a"], ["b"], ["x"], ["y"]]), [0, 1])).toBe(true);
	expect(sameRowsAt(before, result([["new"], ["a"], ["b"]]), [0, 1])).toBe(false);
	expect(sameRowsAt(before, result([["a"], ["b"]]), [2])).toBe(false);
	expect(sameRowsAt(before, result([]), [])).toBe(true);
});

test("a row is found again by its key after others move or it changes", () => {
	const before = result([
		["1", "a"],
		["2", "b"],
	]);
	expect(
		findRow(
			before,
			result([
				["0", "z"],
				["1", "a"],
				["2", "new"],
			]),
			1,
			[0],
		),
	).toBe(2);
	expect(findRow(before, result([["1", "a"]]), 1, [0])).toBeNull();
	expect(findRow(before, before, 5, [0])).toBeNull();
});

test("a row without a usable key is found only where it was, unchanged", () => {
	const before = result([
		["1", "a"],
		[null, "b"],
	]);
	expect(findRow(before, before, 0, [])).toBe(0);
	expect(
		findRow(
			before,
			result([
				["0", "z"],
				["1", "a"],
			]),
			0,
			[],
		),
	).toBeNull();
	expect(
		findRow(
			before,
			result([
				[null, "x"],
				[null, "b"],
			]),
			1,
			[0],
		),
	).toBe(1);
	expect(findRow(before, result([[null, "b"]]), 1, [0])).toBeNull();
});

test("a page of huge cells is too big to remember", () => {
	expect(smallResult(result([["x"]]))).toBe(true);
	expect(smallResult(result([["x".repeat(2_000_001)]]))).toBe(false);
});
