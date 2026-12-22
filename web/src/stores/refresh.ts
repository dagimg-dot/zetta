import { type Accessor, createEffect, createSignal, onCleanup, untrack } from "solid-js";
import type { Request } from "../lib/request";

/** A local database answers in a few milliseconds; the loader stays this long so a press is seen. */
const SHOWN_MS = 400;

const [round, setRound] = createSignal(0);
const [pending, setPending] = createSignal(0);
const [holding, setHolding] = createSignal(false);
let timer: ReturnType<typeof setTimeout> | undefined;
let failed = false;

/** Whether a refresh is still waiting for an answer. */
export const refreshing = () => holding() || pending() > 0;

/** Whether part of the last refresh ended in an error. Read it once `refreshing` is false. */
export const refreshFailed = () => failed;

/** Asks the database again for everything on screen, keeping filters, page, scroll and drafts. */
export function refresh(): void {
	clearTimeout(timer);
	failed = false;
	setHolding(true);
	timer = setTimeout(() => setHolding(false), SHOWN_MS);
	setRound((n) => n + 1);
}

/**
 * Asks `request` again on every refresh. One that is not `active` catches up when it next is, so a
 * hidden tab costs nothing until it is opened. `quiet` leaves it out of `refreshing`, for an answer
 * too slow to hold the button for.
 */
export function followRefresh<K, T>(
	request: Request<K, T>,
	active: Accessor<boolean> = () => true,
	quiet = false,
): void {
	let seen = untrack(round);
	let missed = false;
	let counted = false;
	let closed = false;
	const count = () => {
		if (quiet || counted || !untrack(request.loading)) return;
		counted = true;
		setPending((n) => n + 1);
	};
	createEffect(() => {
		const now = round();
		if (now === seen) return;
		if (!active()) {
			missed = true;
			return;
		}
		seen = now;
		if (!missed) {
			untrack(request.refetch);
			count();
			return;
		}
		missed = false;
		// Becoming active with a new key asks by itself, in an effect that may run after this one.
		queueMicrotask(() => {
			if (closed) return;
			if (!request.loading()) request.refetch();
			count();
		});
	});
	const settle = () => {
		if (!counted) return;
		counted = false;
		if (untrack(request.error)) failed = true;
		setPending((n) => n - 1);
	};
	createEffect(() => {
		if (!request.loading()) settle();
	});
	onCleanup(() => {
		closed = true;
		settle();
	});
}
