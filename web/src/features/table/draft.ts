import { createSignal } from "solid-js";
import type { RowValues } from "../../lib/insert";
import { setView } from "../../stores/view";

/**
 * A row for the Insert pane to start from: a copy to insert anew, or the row itself to update.
 * It lives in memory, not the URL, since a row can be far longer than an address may be.
 */
export interface Draft {
	schema: string;
	table: string;
	purpose: "copy" | "edit";
	row: RowValues;
}

const [draft, setDraft] = createSignal<Draft | null>(null);

export { draft };

/** Opens the Insert pane with a row in it. Back returns to the rows. */
export function openDraft(d: Draft): void {
	setDraft(d);
	setView({ pane: "insert" }, "push");
}

/** Hands the waiting row to the pane of its own table, once. */
export function takeDraft(schema: string, table: string): Draft | null {
	const d = draft();
	if (!d || d.schema !== schema || d.table !== table) return null;
	setDraft(null);
	return d;
}
