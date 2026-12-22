import { expect, test } from "bun:test";
import { batch, createRoot, createSignal } from "solid-js";
import { createRequest } from "../lib/request";
import { followRefresh, refresh, refreshFailed, refreshing } from "./refresh";

/** Past the time the button stays busy for a fast answer. */
const settled = () => Bun.sleep(450);

function follower(options: { active?: boolean; quiet?: boolean } = {}) {
	const asked: string[] = [];
	const [active, setActive] = createSignal(options.active ?? true);
	const [key, setKey] = createSignal("a");
	const answers = { next: () => Bun.sleep(1).then(() => 1) };
	const dispose = createRoot((dispose) => {
		const request = createRequest(
			(k: string) => {
				asked.push(k);
				return answers.next();
			},
			() => (active() ? key() : null),
		);
		followRefresh(request, active, options.quiet);
		return dispose;
	});
	return { asked, setActive, setKey, answers, dispose };
}

test("a refresh asks again and is busy until the answer", async () => {
	const f = follower();
	let answer: (n: number) => void = () => {};
	f.answers.next = () => new Promise((r) => (answer = r));
	await Bun.sleep(5);
	refresh();
	expect(f.asked).toEqual(["a", "a"]);
	await settled();
	expect(refreshing()).toBe(true);
	answer(1);
	await Bun.sleep(5);
	expect(refreshing()).toBe(false);
	expect(refreshFailed()).toBe(false);
	f.dispose();
});

test("a hidden request catches up once when it is shown", async () => {
	const f = follower();
	await Bun.sleep(5);
	f.setActive(false);
	refresh();
	refresh();
	expect(f.asked).toEqual(["a"]);
	f.setActive(true);
	await Bun.sleep(5);
	expect(f.asked).toEqual(["a", "a"]);
	await settled();
	f.dispose();
});

test("shown again on something else, it asks for that once", async () => {
	const f = follower();
	await Bun.sleep(5);
	f.setActive(false);
	refresh();
	batch(() => {
		f.setKey("b");
		f.setActive(true);
	});
	await Bun.sleep(5);
	expect(f.asked).toEqual(["a", "b"]);
	await settled();
	refresh();
	expect(f.asked).toEqual(["a", "b", "b"]);
	await settled();
	f.dispose();
});

test("a failed answer ends the refresh and marks it, until the next one", async () => {
	const f = follower();
	await Bun.sleep(5);
	f.answers.next = () => Promise.reject(new Error("gone"));
	refresh();
	await settled();
	expect(refreshing()).toBe(false);
	expect(refreshFailed()).toBe(true);
	f.answers.next = () => Promise.resolve(1);
	refresh();
	await settled();
	expect(refreshFailed()).toBe(false);
	f.dispose();
});

test("a quiet or a closed request does not hold the button", async () => {
	const never = () => new Promise<number>(() => {});
	const quiet = follower({ quiet: true });
	const closed = follower();
	await Bun.sleep(5);
	quiet.answers.next = never;
	closed.answers.next = never;
	refresh();
	await settled();
	expect(refreshing()).toBe(true);
	closed.dispose();
	expect(refreshing()).toBe(false);
	quiet.dispose();
});
