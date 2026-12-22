import {
	createEffect,
	createMemo,
	createSignal,
	For,
	Match,
	on,
	onCleanup,
	Show,
	Switch,
} from "solid-js";
import { Button } from "../../components/ui/Button";
import { Choice } from "../../components/ui/Choice";
import { CopyButton } from "../../components/ui/CopyButton";
import { ErrorBox } from "../../components/ui/ErrorBox";
import { Icon } from "../../components/ui/icons";
import { Segmented } from "../../components/ui/Segmented";
import { SqlText } from "../../components/ui/SqlText";
import { ApiError, type ResultSet, runQuery, type TableDetail } from "../../lib/api";
import { formatMs } from "../../lib/format";
import {
	changed,
	type Field,
	type FieldMode,
	fixedList,
	initialMode,
	insertSql,
	prefill,
	type RowValues,
	rowKey,
	updateSql,
} from "../../lib/insert";
import { announce } from "../../stores/announce";
import { dialect } from "../../stores/dialect";
import { setView } from "../../stores/view";
import { type Draft, takeDraft } from "./draft";
import { None, Section } from "./parts";
import "./insert.css";

const modes: { value: FieldMode; label: string }[] = [
	{ value: "value", label: "Value" },
	{ value: "null", label: "NULL" },
	{ value: "default", label: "Default" },
];

/** An UPDATE sets a column to a value or NULL; SQLite has no `set x = default`. */
const editModes = modes.filter((m) => m.value !== "default");

type Outcome = { ok: true; result: ResultSet; updated: boolean } | { ok: false; error: ApiError };

/** The row being edited: its key, to find it by, and its values, to tell what changed. */
interface Editing {
	key: { name: string; type: string; value: string | null }[];
	original: RowValues;
}

/** Past this many characters a key value is cut in the heading; the statement keeps it whole. */
const KEY_NOTE_CHARS = 40;

function keyNote(e: Editing): string {
	return e.key
		.map((k) => {
			const v = k.value ?? "null";
			return `${k.name} = ${v.length > KEY_NOTE_CHARS ? `${v.slice(0, KEY_NOTE_CHARS)}…` : v}`;
		})
		.join(", ");
}

/** Columns whose value has a line break, which an input would drop, so they get a text area. */
function tallOf(fields: Record<string, Field>): Set<string> {
	return new Set(Object.keys(fields).filter((name) => fields[name]?.value.includes("\n")));
}

function freshFields(d: TableDetail): Record<string, Field> {
	const soleKey = d.columns.filter((c) => c.primaryKey).length === 1;
	return Object.fromEntries(
		d.columns.map((c) => [c.name, { mode: initialMode(c, soleKey), value: "" }]),
	);
}

/**
 * A form with a field per column that writes one row into the table. Opened on a row from the rows
 * view, it starts from a copy of that row, or edits the row itself through its primary key.
 */
export function InsertPane(props: { detail: TableDetail; readOnly: boolean }) {
	/** Changes only when the table or its columns do, so a refresh behind the form keeps what was typed. */
	const shape = createMemo(
		() =>
			`${props.detail.schema}\0${props.detail.name}\0${props.detail.columns.map((c) => c.name).join("\0")}`,
	);
	const [fields, setFields] = createSignal<Record<string, Field>>(freshFields(props.detail));
	const [editing, setEditing] = createSignal<Editing | null>(null);
	const [tall, setTall] = createSignal<Set<string>>(new Set());
	const [busy, setBusy] = createSignal(false);
	const [outcome, setOutcome] = createSignal<Outcome | null>(null);
	let controller: AbortController | undefined;
	onCleanup(() => controller?.abort());

	/** Starts the form over: empty, or from a row. An edit needs the row's whole key, else it is a copy. */
	const begin = (d: Pick<Draft, "purpose" | "row"> | null) => {
		const key = d?.purpose === "edit" ? rowKey(props.detail.columns, d.row) : null;
		const next = d
			? prefill(props.detail.columns, d.row, key ? "edit" : "copy")
			: freshFields(props.detail);
		setEditing(d && key ? { key, original: d.row } : null);
		setFields(next);
		setTall(tallOf(next));
	};
	begin(takeDraft(props.detail.schema, props.detail.name));

	createEffect(
		on(
			shape,
			() => {
				controller?.abort();
				begin(null);
				setOutcome(null);
				setBusy(false);
			},
			{ defer: true },
		),
	);

	const field = (name: string): Field => fields()[name] ?? { mode: "value", value: "" };
	const patch = (name: string, next: Partial<Field>) =>
		setFields((all) => ({ ...all, [name]: { ...field(name), ...next } }));

	const isChanged = (name: string) => {
		const e = editing();
		return !!e && changed(field(name), e.original[name]);
	};

	/** Null while an edit has changed nothing. */
	const sql = createMemo(() => {
		const target = { schema: props.detail.schema, table: props.detail.name };
		const e = editing();
		if (e)
			return updateSql(
				target,
				props.detail.columns.map((c) => ({
					name: c.name,
					type: c.type,
					allowedValues: c.allowedValues,
					field: field(c.name),
					original: e.original[c.name],
				})),
				e.key,
				dialect(),
				true,
			);
		return insertSql(
			target,
			props.detail.columns.map((c) => ({
				name: c.name,
				type: c.type,
				allowedValues: c.allowedValues,
				field: field(c.name),
			})),
			dialect(),
			props.detail.kind === "table",
		);
	});

	const submit = async (e: Event) => {
		e.preventDefault();
		const text = sql();
		if (busy() || props.readOnly || text === null) return;
		const updating = editing() !== null;
		controller?.abort();
		const ctl = new AbortController();
		controller = ctl;
		setBusy(true);
		setOutcome(null);
		try {
			const result = await runQuery(text, { exact: false }, ctl.signal);
			if (ctl.signal.aborted) return;
			const stored = result.rows[0];
			if (updating && !stored) {
				setOutcome({
					ok: false,
					error: new ApiError(
						"not_found",
						"No row has this key any more. It may have been changed or deleted since it was opened.",
						0,
					),
				});
				return;
			}
			setOutcome({ ok: true, result, updated: updating });
			if (updating && stored) {
				// Keep editing the row as stored, so the next save compares against what is there now.
				begin({
					purpose: "edit",
					row: Object.fromEntries(result.columns.map((c, i) => [c.name, stored[i] ?? null])),
				});
				announce(`Updated a row in ${props.detail.name}`);
			} else {
				begin(null);
				announce(`Inserted a row into ${props.detail.name}`);
			}
		} catch (err) {
			if (ctl.signal.aborted) return;
			setOutcome({
				ok: false,
				error: err instanceof ApiError ? err : new ApiError("internal", String(err), 0),
			});
		} finally {
			if (controller === ctl) setBusy(false);
		}
	};

	/** Listens in the capture phase, so that a focused dropdown does not also take the Enter and open. */
	const onKey = (e: KeyboardEvent) => {
		if (e.key === "Enter" && (e.metaKey || e.ctrlKey)) submit(e);
	};

	/** Clears a new row, or puts an edited row back as it was opened. */
	const reset = () => {
		const e = editing();
		begin(e ? { purpose: "edit", row: e.original } : null);
		setOutcome(null);
	};

	const leaveEdit = () => {
		begin(null);
		setOutcome(null);
	};

	return (
		<form class="sheet insert" onSubmit={submit} on:keydown={{ handleEvent: onKey, capture: true }}>
			<Show when={props.readOnly}>
				<p class="info-hint">
					<Icon name="lock" />
					zetta was started with --read-only, so the database refuses{" "}
					{editing() ? "changes" : "new rows"}. The statement below can still be copied.
				</p>
			</Show>

			<Section
				title={editing() ? "Edit row" : "New row"}
				note={
					<Show when={editing()} fallback={`${props.detail.columns.length}`}>
						{(e) => <span class="mono">{keyNote(e())}</span>}
					</Show>
				}
			>
				<Show
					when={props.detail.columns.length}
					fallback={<None>This table has no columns to fill in.</None>}
				>
					<div class="info-scroll">
						<table class="info-table insert-table">
							<thead>
								<tr>
									<th>Column</th>
									<th>Type</th>
									<th>Set to</th>
									<th class="wide">Value</th>
								</tr>
							</thead>
							<tbody>
								<For each={props.detail.columns}>
									{(c) => {
										const f = () => field(c.name);
										const id = () => `insert-${c.name}`;
										const placeholder = () =>
											f().mode === "null"
												? "NULL"
												: f().mode === "default"
													? (c.default ?? "default")
													: c.allowedValues
														? "Choose a value"
														: "";
										const input = (value: string) => patch(c.name, { mode: "value", value });
										return (
											<tr classList={{ changed: isChanged(c.name) }}>
												<td class="mono strong">
													<div class="key-row">
														<label for={id()}>
															{c.name}
															<Show when={isChanged(c.name)}>
																<span class="sr-only"> (changed)</span>
															</Show>
														</label>
														<Show when={c.primaryKey}>
															<span class="key pk">
																<Icon name="key" />
																PK
															</span>
														</Show>
													</div>
												</td>
												<td class="mono type">
													{c.type}
													<Show when={!c.nullable || c.primaryKey}>
														<span class="muted"> not null</span>
													</Show>
												</td>
												<td>
													<Show when={!c.generated} fallback={<span class="muted">Generated</span>}>
														<Segmented
															legend={`What ${c.name} gets`}
															options={editing() ? editModes : modes}
															value={f().mode}
															onChange={(mode) => patch(c.name, { mode })}
														/>
													</Show>
												</td>
												<td class="wide">
													<Switch
														fallback={
															<input
																type="text"
																id={id()}
																class="mono"
																spellcheck={false}
																autocomplete="off"
																readOnly={c.generated}
																value={f().mode === "value" ? f().value : ""}
																placeholder={placeholder()}
																onInput={(e) => input(e.currentTarget.value)}
															/>
														}
													>
														<Match when={!c.generated && c.allowedValues}>
															{(allowed) => {
																const list = createMemo(() =>
																	fixedList(c.type, allowed(), f(), editing()?.original[c.name]),
																);
																return (
																	<Choice
																		id={id()}
																		label={c.name}
																		class="mono"
																		options={list().options.map((v) => ({ value: v, label: v }))}
																		value={list().value}
																		placeholder={placeholder()}
																		onChange={input}
																	/>
																);
															}}
														</Match>
														<Match when={tall().has(c.name)}>
															<textarea
																id={id()}
																class="mono"
																spellcheck={false}
																autocomplete="off"
																readOnly={c.generated}
																rows={Math.min(8, f().value.split("\n").length)}
																value={f().mode === "value" ? f().value : ""}
																placeholder={placeholder()}
																onInput={(e) => input(e.currentTarget.value)}
															/>
														</Match>
													</Switch>
												</td>
											</tr>
										);
									}}
								</For>
							</tbody>
						</table>
					</div>
				</Show>
			</Section>

			<Section title="Statement">
				<Show when={sql()} fallback={<None>Change a field to build the UPDATE for this row.</None>}>
					{(text) => (
						<pre class="def-block insert-sql">
							<SqlText text={text()} />
						</pre>
					)}
				</Show>
				<div class="insert-bar">
					<Button
						type="submit"
						variant="primary"
						icon={editing() ? "check" : "plus"}
						kbd="Mod+Enter"
						busy={busy()}
						disabled={props.readOnly || sql() === null}
					>
						{editing() ? "Save changes" : "Insert row"}
					</Button>
					<Button variant="quiet" onClick={reset}>
						{editing() ? "Revert" : "Clear"}
					</Button>
					<Show when={editing()}>
						<Button variant="quiet" icon="plus" onClick={leaveEdit}>
							New row instead
						</Button>
					</Show>
					<span class="spacer" />
					<CopyButton variant="quiet" text={() => sql() ?? ""} what="the statement">
						Copy
					</CopyButton>
				</div>
			</Section>

			<Show when={outcome()}>
				{(o) => {
					const value = o();
					if (!value.ok) return <ErrorBox error={value.error} />;
					const r = value.result;
					return (
						<div class="insert-done" role="status">
							<p>
								<Icon name="check" />
								{value.updated ? "Updated" : "Inserted"}{" "}
								{r.rowCount === 1 || !r.rows.length ? "a row" : `${r.rowCount} rows`} in{" "}
								{formatMs(r.elapsedMs)}.
								<Button
									variant="quiet"
									size="sm"
									icon="go"
									onClick={() => setView({ pane: "rows" }, "push")}
								>
									Show rows
								</Button>
							</p>
							<Show when={r.rows[0]}>
								{(row) => (
									<div class="info-scroll">
										<table class="info-table">
											<tbody>
												<For each={r.columns}>
													{(col, i) => (
														<tr>
															<td class="mono strong">{col.name}</td>
															<td class="mono">
																<Show
																	when={row()[i()] !== null}
																	fallback={<span class="muted">null</span>}
																>
																	{row()[i()]}
																</Show>
															</td>
														</tr>
													)}
												</For>
											</tbody>
										</table>
									</div>
								)}
							</Show>
						</div>
					);
				}}
			</Show>
		</form>
	);
}
