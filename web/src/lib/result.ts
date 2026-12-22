import type { ResultSet } from "./api";

/** Past this many characters of cells a page is not worth holding on to for a return visit. */
const MAX_REMEMBERED_CHARS = 2_000_000;

/** Whether two results show the same thing; how long each took does not count. */
export function sameResult(a: ResultSet, b: ResultSet): boolean {
	if (a.rows.length !== b.rows.length || a.columns.length !== b.columns.length) return false;
	if (a.truncated !== b.truncated || a.rowCount !== b.rowCount) return false;
	for (let c = 0; c < a.columns.length; c++) {
		if (a.columns[c]?.name !== b.columns[c]?.name || a.columns[c]?.type !== b.columns[c]?.type)
			return false;
	}
	for (let r = 0; r < a.rows.length; r++) {
		const x = a.rows[r] ?? [];
		const y = b.rows[r] ?? [];
		if (x.length !== y.length) return false;
		for (let c = 0; c < x.length; c++) if (x[c] !== y[c]) return false;
	}
	return true;
}

/** Whether the rows at `picked` are the same ones in both results, so a selection by index still holds. */
export function sameRowsAt(a: ResultSet, b: ResultSet, picked: Iterable<number>): boolean {
	for (const i of picked) {
		const x = a.rows[i];
		const y = b.rows[i];
		if (!x || !y || x.length !== y.length || x.some((v, c) => v !== y[c])) return false;
	}
	return true;
}

/**
 * Where the row at `row` of `a` is in `b`, by the values of its `key` columns. Without a key, or with
 * a null in it, only an identical row in the same place counts. Null when it is not there.
 */
export function findRow(
	a: ResultSet,
	b: ResultSet,
	row: number,
	key: readonly number[],
): number | null {
	const from = a.rows[row];
	if (!from) return null;
	if (!key.length || key.some((c) => from[c] == null)) return sameRowsAt(a, b, [row]) ? row : null;
	const at = b.rows.findIndex((r) => key.every((c) => r[c] === from[c]));
	return at < 0 ? null : at;
}

export function smallResult(r: ResultSet): boolean {
	let chars = 0;
	for (const row of r.rows) {
		for (const cell of row) chars += cell?.length ?? 0;
		if (chars > MAX_REMEMBERED_CHARS) return false;
	}
	return true;
}
